import CapsoTestSupport
import CoreGraphics
import CoreText
import Foundation
import os
import Testing
import Vision
@testable import OCRKit

@Suite("OCRKit")
struct OCRKitTests {
    @Test("OneShotContinuation ignores second resume")
    func oneShotContinuationIgnoresSecondResume() async throws {
        let value: String = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            let oneShot = OneShotContinuation(continuation)

            #expect(oneShot.resume(returning: "first"))
            #expect(!oneShot.resume(returning: "second"))
        }

        #expect(value == "first")
    }

    @Test("Prewarm succeeds only when Vision reads both Chinese and English samples")
    func prewarmRecognizesSamples() async {
        #expect(await TextRecognizer.prewarm())
    }

    @Test("A single accurate read must recognize both languages before marking preparation complete")
    func prewarmRequiresBothLanguages() async {
        enum Input: CaseIterable { case both, firstOnly, secondOnly, failure }
        for input in Input.allCases {
            let levels = Locked<[VNRequestTextRecognitionLevel]>([])
            let succeeded = await TextRecognizer.prewarm { image, batch in
                let request = try #require(batch.first as? VNRecognizeTextRequest)
                #expect(batch.count == 1)
                levels.withLock { $0.append(request.recognitionLevel) }
                guard input != .failure, levels.value.count == 1 else { throw Self.accurateEngineError }
                let source: CGImage
                if input == .both {
                    source = image
                } else {
                    let half = image.height / 2
                    let row = CGRect(x: 0, y: input == .firstOnly ? 0 : half, width: image.width, height: half)
                    source = try #require(image.cropping(to: row))
                }
                try VNImageRequestHandler(cgImage: source, options: [:]).perform(batch)
            }
            #expect(succeeded == (input == .both))
            #expect(levels.value == [.accurate])
        }
    }

    // MARK: - Neural engine fallback

    private static let accurateEngineError = NSError(
        domain: "TextRecognition.CRImageReaderError",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "The operation couldn’t be completed. (TextRecognition.CRImageReaderError error 1.)"]
    )

    private func blankImage() throws -> CGImage {
        try makeSolidImage(width: 8, height: 8, rgba: .clear)
    }

    private func sampleImage() throws -> CGImage {
        let context = try makeBitmapContext(width: 640, height: 96)
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 96))
        let text = NSAttributedString(string: "Sample document", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 44, nil)
        ])
        context.textPosition = CGPoint(x: 28, y: 30)
        CTLineDraw(CTLineCreateWithAttributedString(text), context)
        return try #require(context.makeImage())
    }

    /// Drive the text-only path through the same request runner as combined OCR.
    private func recognizeWithVision(
        image: CGImage,
        level: RecognitionLevel = .accurate,
        limiter: VisionConcurrencyLimiter = TextRecognizer.visionConcurrencyLimiter,
        allowsFastFallback: @escaping @Sendable () -> Bool = { true },
        onRequestCreated: (@Sendable (VNRecognizeTextRequest, VisionRequestCancellationState) -> Void)? = nil,
        performRequest: @escaping @Sendable (CGImage, VNRecognizeTextRequest) throws -> Void
    ) async throws -> [TextRegion] {
        let partial = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: .init(includeBarcodes: false, detectURLs: false, level: level),
            limiter: limiter,
            allowsFastFallback: allowsFastFallback,
            onRequestsCreated: { batch, state in
                if let request = batch.first as? VNRecognizeTextRequest { onRequestCreated?(request, state) }
            },
            performRequests: { image, batch in
                #expect(batch.count == 1)
                try performRequest(image, #require(batch.first as? VNRecognizeTextRequest))
            }
        )
        if let error = partial.textError { throw error }
        return partial.result.textRegions
    }

    /// A degraded system Neural Engine fails every `.accurate` request. The
    /// capture must still produce text by degrading to the `.fast` level
    /// instead of surfacing the error to the user.
    @Test("Accurate failure falls back to fast")
    func accurateFailureFallsBackToFast() async throws {
        let image = try sampleImage()
        let levels = Locked<[VNRequestTextRecognitionLevel]>([])

        let regions = try await recognizeWithVision(image: image) { input, request in
            let level = request.recognitionLevel
            levels.withLock { $0.append(level) }
            if level == .accurate { throw Self.accurateEngineError }
            try VNImageRequestHandler(cgImage: input, options: [:]).perform([request])
        }

        #expect(levels.value == [.accurate, .fast])
        #expect(regions.map(\.text) == ["Sample document"])
    }

    /// `.fast` can't read CJK, so falling back would hand the user garbage.
    /// Without fallback support the original accurate error must surface.
    @Test("No fallback when fast cannot read user languages")
    func noFallbackWhenFastCannotReadUserLanguages() async throws {
        let image = try blankImage()
        let levels = Locked<[VNRequestTextRecognitionLevel]>([])

        do {
            _ = try await recognizeWithVision(image: image, allowsFastFallback: { false }) { _, request in
                let level = request.recognitionLevel
                levels.withLock { $0.append(level) }
                throw Self.accurateEngineError
            }
            Issue.record("Expected the accurate failure to propagate")
        } catch {
            #expect((error as NSError).domain == "TextRecognition.CRImageReaderError")
        }

        #expect(levels.value == [.accurate])
    }

    @Test("Fast supports only Latin script languages")
    func fastSupportsOnlyLatinScriptLanguages() {
        let fast = ["en-US", "fr-FR", "it-IT", "de-DE", "es-ES", "pt-BR"]
        #expect(TextRecognizer.fastSupports(["en-GB", "de-CH"], fastLanguages: fast))
        #expect(!TextRecognizer.fastSupports(["zh-Hans-CN"], fastLanguages: fast))
        #expect(!TextRecognizer.fastSupports(["en-US", "ja-JP"], fastLanguages: fast))
        #expect(!TextRecognizer.fastSupports(["ko-KR"], fastLanguages: []))
    }

    @Test("Interface language changes never enable or disable the system OCR fallback")
    func interfaceLanguageDoesNotChangeFastFallback() throws {
        final class LanguageDefaults: UserDefaults {
            var system: [String] = []
            var app: [String] = []
            override func persistentDomain(forName name: String) -> [String: Any]? {
                ["AppleLanguages": name == UserDefaults.globalDomain ? system : app]
            }
        }
        let defaults = try #require(LanguageDefaults(suiteName: "ocr.languages.\(UUID())"))
        let fast = ["en-US", "de-DE"]
        for script in ["ja-JP", "zh-Hans-CN", "ko-KR"] {
            defaults.system = ["en-US"]
            defaults.app = [script, "en-US"]
            let english = TextRecognizer.preferredRecognitionLanguages(in: defaults, preferred: defaults.app)
            #expect(TextRecognizer.fastSupports(english, fastLanguages: fast))

            defaults.system = [script, "en-US"]
            defaults.app = ["en-US", script]
            let multilingual = TextRecognizer.preferredRecognitionLanguages(in: defaults, preferred: defaults.app)
            #expect(!TextRecognizer.fastSupports(multilingual, fastLanguages: fast))
        }
        defaults.app = []
        #expect(TextRecognizer.preferredRecognitionLanguages(in: defaults, preferred: ["de-DE"]) == ["de-DE"])
        defaults.app = ["en-US"]
        defaults.system = []
        #expect(TextRecognizer.preferredRecognitionLanguages(in: defaults, preferred: ["ja-JP"]) == ["ja-JP"])
    }

    /// A successful `.accurate` request must not pay for a second pass.
    @Test("Accurate success does not fall back")
    func accurateSuccessDoesNotFallBack() async throws {
        let image = try sampleImage()
        let levels = Locked<[VNRequestTextRecognitionLevel]>([])

        let regions = try await recognizeWithVision(image: image) { input, request in
            levels.withLock { $0.append(request.recognitionLevel) }
            try VNImageRequestHandler(cgImage: input, options: [:]).perform([request])
        }

        #expect(levels.value == [.accurate])
        #expect(regions.map(\.text) == ["Sample document"])
    }

    /// `.fast` is already the fallback, so its failure is the real error and
    /// must propagate rather than being retried or masked.
    @Test("Fast failure propagates without retry")
    func fastFailurePropagatesWithoutRetry() async throws {
        let image = try blankImage()
        let levels = Locked<[VNRequestTextRecognitionLevel]>([])

        do {
            _ = try await recognizeWithVision(image: image, level: .fast) { _, request in
                let level = request.recognitionLevel
                levels.withLock { $0.append(level) }
                throw Self.accurateEngineError
            }
            Issue.record("Expected the fast-level failure to propagate")
        } catch {
            #expect((error as NSError).domain == "TextRecognition.CRImageReaderError")
        }

        #expect(levels.value == [.fast])
    }

    /// When the fallback fails too, the reported error must stay the original
    /// `.accurate` failure so the user still sees the real cause.
    @Test("Fallback failure reports original error")
    func fallbackFailureReportsOriginalError() async throws {
        let image = try blankImage()
        let levels = Locked<[VNRequestTextRecognitionLevel]>([])

        do {
            _ = try await recognizeWithVision(image: image) { _, request in
                let level = request.recognitionLevel
                levels.withLock { $0.append(level) }
                if level == .fast {
                    throw NSError(domain: "TextRecognition.FastFailure", code: 7)
                }
                throw Self.accurateEngineError
            }
            Issue.record("Expected recognition to fail")
        } catch {
            #expect((error as NSError).domain == "TextRecognition.CRImageReaderError")
        }

        #expect(levels.value == [.accurate, .fast])
    }

    @Test("Cancellation short-circuits before fast fallback retry")
    func cancellationShortCircuitsBeforeFastFallback() async throws {
        let image = try blankImage()
        let levels = Locked<[VNRequestTextRecognitionLevel]>([])

        let task = Task {
            try await recognizeWithVision(image: image) { _, request in
                let level = request.recognitionLevel
                levels.withLock { $0.append(level) }
                throw CancellationError()
            }
        }

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(levels.value == [.accurate])
    }

    @Test("A late engine failure after cancellation cannot start fast fallback")
    func lateEngineFailureAfterCancellation() async throws {
        let image = try blankImage()
        let limiter = VisionConcurrencyLimiter(maxConcurrent: 1)
        let entered = AsyncSignal()
        let finish = DispatchSemaphore(value: 0)
        defer { finish.signal() }
        let levels = Locked<[VNRequestTextRecognitionLevel]>([])
        let task = Task {
            try await recognizeWithVision(image: image, limiter: limiter) { _, request in
                let level = request.recognitionLevel
                levels.withLock { $0.append(level) }
                if level == .accurate {
                    entered.signal()
                    #expect(finish.wait(timeout: .now() + 5) == .success)
                }
                throw Self.accurateEngineError
            }
        }
        try #require(try await entered.wait(timeout: .seconds(5)))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        finish.signal()
        // The caller resumes before Vision drains. Wait for the worker before checking retries.
        let permit = try await limiter.acquire()
        permit.release()
        #expect(levels.value == [.accurate])
    }

    @Test("Pre-cancelled recognize throws CancellationError without running Vision")
    func preCancelledRecognizeThrowsCancellationError() async throws {
        let image = try blankImage()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await TextRecognizer.recognize(
                image: image,
                level: .accurate,
                detectURLs: false,
                qos: .utility
            )
        }

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch {
            #expect(error is CancellationError)
        }
    }

    @Test("Row sorting handles staircase Y positions safely and orders rows left-to-right")
    func rowSortingHandlesStaircaseYPositions() {
        let regions = [
            TextRegion(text: "row2-right", boundingBox: CGRect(x: 120, y: 18, width: 40, height: 10), confidence: 1),
            TextRegion(text: "row1-right", boundingBox: CGRect(x: 100, y: 0, width: 40, height: 10), confidence: 1),
            TextRegion(text: "row1-left", boundingBox: CGRect(x: 20, y: 6, width: 40, height: 10), confidence: 1),
            TextRegion(text: "row2-left", boundingBox: CGRect(x: 10, y: 16, width: 40, height: 10), confidence: 1),
        ]
        let sorted = TextRecognizer.sortTopToBottomLeftToRight(regions, rowTolerance: 10)
        #expect(sorted.map(\.text) == ["row1-left", "row1-right", "row2-left", "row2-right"])
    }

    @Test("Vision request and cancellation state deallocate after success without retain cycle")
    func visionRequestDeallocatesAfterSuccess() async throws {
        let image = try blankImage()
        let probe = WeakVisionProbe()

        let regions = try await recognizeWithVision(
            image: image,
            level: .fast,
            onRequestCreated: { request, state in
                probe.record(request: request, state: state)
            },
            performRequest: { _, request in
                request.completionHandler?(request, nil)
            }
        )

        #expect(regions.isEmpty)
        let released = await probe.waitForDeallocation()
        #expect(released, "VNRecognizeTextRequest and VisionRequestCancellationState must deallocate after success")
    }

    @Test("Vision request and cancellation state deallocate after completion error and perform error")
    func visionRequestDeallocatesAfterFailure() async throws {
        let image = try blankImage()
        let completionProbe = WeakVisionProbe()

        do {
            _ = try await recognizeWithVision(
                image: image,
                allowsFastFallback: { false },
                onRequestCreated: { request, state in
                    completionProbe.record(request: request, state: state)
                },
                performRequest: { _, request in
                    request.completionHandler?(request, Self.accurateEngineError)
                }
            )
            Issue.record("Expected completion error")
        } catch {
            #expect((error as NSError).domain == "TextRecognition.CRImageReaderError")
        }
        #expect(await completionProbe.waitForDeallocation())

        let performProbe = WeakVisionProbe()
        do {
            _ = try await recognizeWithVision(
                image: image,
                allowsFastFallback: { false },
                onRequestCreated: { request, state in
                    performProbe.record(request: request, state: state)
                },
                performRequest: { _, _ in
                    throw Self.accurateEngineError
                }
            )
            Issue.record("Expected perform error")
        } catch {
            #expect((error as NSError).domain == "TextRecognition.CRImageReaderError")
        }
        #expect(await performProbe.waitForDeallocation())
    }

    @Test("Vision request and cancellation state deallocate after mid-flight cancellation")
    func visionRequestDeallocatesAfterCancellation() async throws {
        let image = try blankImage()
        let probe = WeakVisionProbe()
        let enteredPerform = AsyncSignal()
        let releasePerform = DispatchSemaphore(value: 0)

        let task = Task {
            try await recognizeWithVision(
                image: image,
                allowsFastFallback: { false },
                onRequestCreated: { request, state in
                    probe.record(request: request, state: state)
                },
                performRequest: { _, _ in
                    enteredPerform.signal()
                    _ = releasePerform.wait(timeout: .now() + 5)
                }
            )
        }
        defer { releasePerform.signal() }

        let started = try await enteredPerform.wait(timeout: .seconds(5))
        #expect(started)

        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch {
            #expect(error is CancellationError)
        }

        releasePerform.signal()
        #expect(await probe.waitForDeallocation())
    }

    @Test("Vision OCR concurrency limiter bounds concurrent requests and cancels queued waiters")
    func visionConcurrencyLimiterBoundsParallelRequests() async throws {
        let image = try blankImage()
        let limiter = VisionConcurrencyLimiter(maxConcurrent: 2)
        let counters = OSAllocatedUnfairLock(initialState: (active: 0, peak: 0))
        let twoRunning = AsyncSignal()
        let releaseFirstTwo = DispatchSemaphore(value: 0)

        let runner: @Sendable (CGImage, VNRecognizeTextRequest) -> Void = { _, request in
            let currentActive = counters.withLock { c -> Int in
                c.active += 1
                c.peak = max(c.peak, c.active)
                return c.active
            }
            if currentActive == 2 {
                twoRunning.signal()
            }
            _ = releaseFirstTwo.wait(timeout: .now() + 2.0)
            counters.withLock { c in
                c.active -= 1
            }
            request.completionHandler?(request, nil)
        }

        // Launch 2 active tasks to saturate both permits.
        defer {
            releaseFirstTwo.signal()
            releaseFirstTwo.signal()
        }
        let t1 = Task {
            try await recognizeWithVision(
                image: image, level: .fast, limiter: limiter, performRequest: runner
            )
        }
        let t2 = Task {
            try await recognizeWithVision(
                image: image, level: .fast, limiter: limiter, performRequest: runner
            )
        }

        #expect(try await twoRunning.wait(timeout: .seconds(2)))
        #expect(counters.withLock { $0.active == 2 })

        // Queue a 3rd task and wait until it is actually registered in the limiter queue before cancelling.
        let queuedCancelled = Task {
            try await recognizeWithVision(
                image: image, level: .fast, limiter: limiter, performRequest: runner
            )
        }
        try #require(try await waitUntil(timeout: .seconds(5)) { limiter.debugQueuedWaiterCount >= 1 })
        queuedCancelled.cancel()

        do {
            _ = try await queuedCancelled.value
            Issue.record("Expected queued waiter to fail with CancellationError")
        } catch {
            #expect(error is CancellationError)
        }

        // Release both active tasks and verify subsequent requests still acquire permits cleanly (no leak).
        releaseFirstTwo.signal()
        releaseFirstTwo.signal()
        _ = try await t1.value
        _ = try await t2.value

        let followUp = try await recognizeWithVision(
            image: image, level: .fast, limiter: limiter,
            performRequest: { _, request in
                request.completionHandler?(request, nil)
            }
        )
        #expect(followUp.isEmpty)

        let peak = counters.withLock { $0.peak }
        #expect(peak == 2)
        #expect(limiter.peakConcurrentCount == 2)
    }
}

private final class WeakVisionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private weak var request: VNRecognizeTextRequest?
    private weak var state: VisionRequestCancellationState?

    func record(request: VNRecognizeTextRequest, state: VisionRequestCancellationState) {
        lock.withLock {
            self.request = request
            self.state = state
        }
    }

    var isDeallocated: Bool {
        lock.withLock {
            request == nil && state == nil
        }
    }

    func waitForDeallocation(timeout: Duration = .seconds(2)) async -> Bool {
        (try? await waitUntil(timeout: timeout) { self.isDeallocated }) ?? isDeallocated
    }
}

/// Minimal lock box so the injected runners can record call arguments from
/// Vision's background callback without tripping strict concurrency.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func withLock(_ body: (inout Value) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&storage)
    }
}
