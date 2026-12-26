// Packages/OCRKit/Tests/OCRKitTests/VisionImageAnalyzerTests.swift

import CapsoTestSupport
import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import Foundation
import os
import Testing
import Vision
@testable import OCRKit

@Suite("VisionImageAnalyzer", .serialized)
struct VisionImageAnalyzerTests {

    private static let crImageReaderError = NSError(
        domain: "TextRecognition.CRImageReaderError",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: "The operation couldn’t be completed. (TextRecognition.CRImageReaderError error 1.)"]
    )

    /// Renders a composite screenshot containing printed text, a URL, a sensitive email, and a real QR code.
    private static func makeCompositeImage(width: Int, height: Int) throws -> CGImage {
        let context = try makeBitmapContext(width: width, height: height)
        context.setFillColor(TestRGBA.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let scale = CGFloat(width) / 1280.0
        let font = CTFontCreateWithName("Helvetica" as CFString, max(24, 34 * scale), nil)
        let lines = [
            "Capso Unified Vision OCR Pipeline",
            "Contact jane.doe@example.com for details",
            "Docs https://capso.app/docs/guide",
        ]
        for (idx, text) in lines.enumerated() {
            let attr = NSAttributedString(
                string: text,
                attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
            )
            let line = CTLineCreateWithAttributedString(attr)
            context.textPosition = CGPoint(
                x: 60 * scale,
                y: CGFloat(height) - (140 + CGFloat(idx) * 90) * scale
            )
            CTLineDraw(line, context)
        }

        // Draw a crisp QR code in the lower-right quadrant.
        let qrFilter = CIFilter.qrCodeGenerator()
        qrFilter.message = Data("https://capso.app/qr".utf8)
        let qrOutput = try #require(qrFilter.outputImage)
        let qrImage = try #require(CIContext().createCGImage(qrOutput, from: qrOutput.extent))
        context.interpolationQuality = .none
        let qrSize = 260 * scale
        context.draw(
            qrImage,
            in: CGRect(
                x: CGFloat(width) - qrSize - 80 * scale,
                y: 80 * scale,
                width: qrSize,
                height: qrSize
            )
        )

        return try #require(context.makeImage())
    }

    @Test("Combined VisionImageAnalyzer matches TextRecognizer, BarcodeRecognizer, and SensitiveDataDetector")
    func singlePassParityAcrossAllThreeOutputs() async throws {
        let image = try Self.makeCompositeImage(width: 1280, height: 720)

        let baselineText = try await TextRecognizer.recognize(image: image, languages: ["en-US"], level: .accurate, detectURLs: true)
        let baselineCodes = try await BarcodeRecognizer.detectQRCodes(in: image)
        let baselineSensitive = try await SensitiveDataDetector.detectRegions(in: image, languages: ["en-US"], level: .accurate)

        let unified = try await VisionImageAnalyzer.analyze(
            image: image,
            options: VisionImageAnalysisOptions(
                includeText: true,
                includeBarcodes: true,
                includeSensitiveData: true,
                detectURLs: true,
                languages: ["en-US"],
                level: .accurate,
                usesLanguageCorrection: false
            )
        )

        #expect(!unified.textRegions.isEmpty)
        #expect(unified.textRegions.contains { $0.text.contains("Capso") })
        #expect(unified.textRegions.contains { $0.isURL && $0.text.contains("https://capso.app/docs/guide") })
        #expect(unified.barcodeRegions.map(\.text) == baselineCodes.map(\.text))
        #expect(unified.barcodeRegions.allSatisfy { $0.isQRCode })
        #expect(unified.sensitiveRegions.map(\.kind) == baselineSensitive.map(\.kind))
        #expect(unified.sensitiveRegions.map(\.matchedText) == baselineSensitive.map(\.matchedText))
        #expect(unified.sensitiveRegions.first?.matchedText.contains("jane.doe@example.com") == true)

        // Verify exact-box bounding box parity with standalone SensitiveDataDetector.
        let unifiedBox = try #require(unified.sensitiveRegions.first?.boundingBox)
        let baselineBox = try #require(baselineSensitive.first?.boundingBox)
        #expect(abs(unifiedBox.minX - baselineBox.minX) <= 4)
        #expect(abs(unifiedBox.maxX - baselineBox.maxX) <= 4)
        #expect(abs(unifiedBox.minY - baselineBox.minY) <= 4)
        #expect(abs(unifiedBox.maxY - baselineBox.maxY) <= 4)
        #expect(!baselineText.isEmpty)
    }

    @Test("Combines barcode and text requests in a single perform([barcodeRequest, textRequest]) batch")
    func executesBothRequestsInSingleBatch() async throws {
        let image = try Self.makeCompositeImage(width: 256, height: 256)
        let batchSizes = OSAllocatedUnfairLock(initialState: [Int]())

        let partial = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: VisionImageAnalysisOptions(includeText: true, includeBarcodes: true, includeSensitiveData: true),
            performRequests: { _, batch in
                let count = batch.count
                batchSizes.withLock { $0.append(count) }
            }
        )

        #expect(partial.textError == nil)
        #expect(partial.barcodeError == nil)
        #expect(batchSizes.withLock { $0 } == [2])
    }

    @Test("Degraded ANE retries fast level on same pass and preserves barcodes on failure")
    func degradedANEFallbackAndPartialRecovery() async throws {
        let image = try Self.makeCompositeImage(width: 256, height: 256)
        let seenLevels = OSAllocatedUnfairLock(initialState: [VNRequestTextRecognitionLevel]())

        // 1. Accurate throws -> fast retry succeeds
        let recovered = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: VisionImageAnalysisOptions(includeText: true, includeBarcodes: true, level: .accurate),
            allowsFastFallback: { true },
            performRequests: { _, batch in
                if let textReq = batch.compactMap({ $0 as? VNRecognizeTextRequest }).first {
                    let level = textReq.recognitionLevel
                    seenLevels.withLock { $0.append(level) }
                    if level == .accurate {
                        throw Self.crImageReaderError
                    }
                }
            }
        )
        #expect(recovered.textError == nil)
        #expect(seenLevels.withLock { $0 } == [.accurate, .fast])

        // 2. No fast fallback -> analyzeBestEffort returns textError without throwing away partial result
        let partialFail = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: VisionImageAnalysisOptions(includeText: true, includeBarcodes: true, level: .accurate),
            allowsFastFallback: { false },
            performRequests: { _, batch in
                if batch.contains(where: { $0 is VNRecognizeTextRequest }) {
                    throw Self.crImageReaderError
                }
            }
        )
        #expect((partialFail.textError as NSError?)?.domain == "TextRecognition.CRImageReaderError")
    }

    @Test("Preserves barcodeError independently when both barcode and text fail and fast text fallback succeeds")
    func preservesBarcodeErrorWhenBothFailAndFastFallbackSucceeds() async throws {
        let image = try Self.makeCompositeImage(width: 256, height: 256)
        let barcodeErr = NSError(
            domain: "VisionBarcodeTest",
            code: 42,
            userInfo: [NSLocalizedDescriptionKey: "Simulated barcode failure"]
        )
        let seenLevels = OSAllocatedUnfairLock(initialState: [VNRequestTextRecognitionLevel]())

        let partial = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: VisionImageAnalysisOptions(includeText: true, includeBarcodes: true, level: .accurate),
            allowsFastFallback: { true },
            performRequests: { _, batch in
                if let barcodeReq = batch.compactMap({ $0 as? VNDetectBarcodesRequest }).first,
                   let textReq = batch.compactMap({ $0 as? VNRecognizeTextRequest }).first {
                    let level = textReq.recognitionLevel
                    seenLevels.withLock { $0.append(level) }
                    barcodeReq.completionHandler?(barcodeReq, barcodeErr)
                    textReq.completionHandler?(textReq, Self.crImageReaderError)
                    throw Self.crImageReaderError
                }
                if let textReq = batch.compactMap({ $0 as? VNRecognizeTextRequest }).first {
                    let level = textReq.recognitionLevel
                    seenLevels.withLock { $0.append(level) }
                    // Fast fallback succeeds cleanly.
                }
            }
        )

        #expect(seenLevels.withLock { $0 } == [.accurate, .fast])
        #expect(partial.textError == nil)
        #expect((partial.barcodeError as NSError?)?.domain == "VisionBarcodeTest")
        #expect((partial.barcodeError as NSError?)?.code == 42)
        #expect(partial.result.barcodeRegions.isEmpty)
    }

    @Test("Only a failed tile retries at fast level and QR codes are scanned once")
    func tileDegradation() async throws {
        let image = try Self.makeCompositeImage(width: 2560, height: 1440)
        let attempts = OSAllocatedUnfairLock(initialState: [String]())
        let result = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: .init(includeSensitiveData: true, languages: ["en-US"]),
            limiter: VisionConcurrencyLimiter(maxConcurrent: 1),
            allowsFastFallback: { true },
            performRequests: { input, batch in
                let text = try #require(batch.last as? VNRecognizeTextRequest)
                let label = "\(input.width)x\(input.height)" + (text.recognitionLevel == .fast ? " fast" : " accurate")
                let index = attempts.withLock { list in
                    list.append(label)
                    return list.count
                }
                #expect(batch.count == (index == 1 ? 2 : 1))
                if index == 2 {
                    text.completionHandler?(text, Self.crImageReaderError)
                } else {
                    try VNImageRequestHandler(cgImage: input, options: [:]).perform(batch)
                }
            }
        )
        #expect(result.textError == nil)
        #expect(result.result.barcodeRegions.map(\.text) == ["https://capso.app/qr"])
        #expect(!result.result.textRegions.isEmpty)
        let calls = attempts.withLock { $0 }
        try #require(calls.count >= 4)
        #expect(calls.first == "2560x1440 accurate")
        #expect(calls[2] == calls[1].replacingOccurrences(of: " accurate", with: " fast"))
        #expect(calls.dropFirst(3).allSatisfy { $0.hasSuffix(" accurate") })
    }

    @Test("A failed tile preserves real QR results and the initial CR error", arguments: ["en-US", "zh-Hans"])
    func tileFailure(language: String) async throws {
        let image = try Self.makeCompositeImage(width: 2560, height: 1440)
        let attempts = OSAllocatedUnfairLock(initialState: [VNRequestTextRecognitionLevel]())
        let result = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: .init(languages: [language]),
            allowsFastFallback: { true },
            performRequests: { input, batch in
                let text = try #require(batch.last as? VNRecognizeTextRequest)
                let level = text.recognitionLevel
                attempts.withLock { $0.append(level) }
                if input.width == image.width {
                    try VNImageRequestHandler(cgImage: input, options: [:]).perform(batch)
                } else if level == .accurate {
                    throw Self.crImageReaderError
                } else {
                    text.completionHandler?(text, NSError(domain: "FastFailure", code: 1))
                }
            }
        )
        #expect((result.textError as NSError?) == Self.crImageReaderError)
        #expect(result.barcodeError == nil)
        #expect(result.result.barcodeRegions.map(\.text) == ["https://capso.app/qr"])
        #expect(result.result.textRegions.isEmpty)
        #expect(result.textBeforeTileFailure.contains { $0.text.contains("Capso") })
        #expect(result.textBeforeTileFailure.contains { $0.isURL && $0.text.contains("https://capso.app/docs") })
        let expected: [VNRequestTextRecognitionLevel] = language == "en-US"
            ? [.accurate, .accurate, .fast] : [.accurate, .accurate]
        #expect(attempts.withLock { $0 } == expected)
    }

    @Test("A failed tile keeps the exact whole-image masks with or without OCR text", arguments: [false, true])
    func sensitiveTileFailure(includeText: Bool) async throws {
        let image = try Self.makeCompositeImage(width: 2560, height: 1440)
        let first = OSAllocatedUnfairLock(initialState: [SensitiveRegion]())
        let partial = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: .init(
                includeText: includeText, includeBarcodes: false, includeSensitiveData: true,
                languages: ["en-US"], usesLanguageCorrection: false
            ),
            allowsFastFallback: { false },
            performRequests: { input, batch in
                guard input.width == image.width else { throw Self.crImageReaderError }
                try VNImageRequestHandler(cgImage: input, options: [:]).perform(batch)
                let request = try #require(batch.last as? VNRecognizeTextRequest)
                let masks = SensitiveDataDetector.detectRegions(
                    from: request.results ?? [], imageSize: CGSize(width: input.width, height: input.height)
                )
                first.withLock { $0 = masks }
            }
        )
        #expect((partial.textError as NSError?) == Self.crImageReaderError)
        #expect(partial.textBeforeTileFailure.isEmpty == !includeText)
        let expected = first.withLock { $0 }
        #expect(expected.contains { $0.matchedText.contains("jane.doe@example.com") })
        #expect(partial.result.sensitiveRegions == expected)
    }

    @Test("Sensitive recovery can add matches but cannot shrink a known mask", arguments: [false, true])
    func sensitiveRecovery(hasFirstMatch: Bool) async throws {
        let original = SensitiveRegion(
            kind: .email, matchedText: "sender42@example.org",
            boundingBox: CGRect(x: 20, y: 30, width: 220, height: 26)
        )
        let shortened = SensitiveRegion(
            kind: .email, matchedText: "42@example.org",
            boundingBox: CGRect(x: 76, y: 30, width: 164, height: 26)
        )
        let another = SensitiveRegion(
            kind: .email, matchedText: original.matchedText,
            boundingBox: original.boundingBox.offsetBy(dx: 0, dy: 100)
        )
        let first = hasFirstMatch ? [original] : []
        let result = VisionImageAnalysisResult(textRegions: [], barcodeRegions: [], sensitiveRegions: first)
        let complete = try await SensitiveDataDetector.resolveRegions(from: .init(result: result)) { _ in
            Issue.record("A complete scan must not retry, even when no matches were found")
            return []
        }
        #expect(complete == first)

        let partial = VisionImagePartialAnalysisResult(result: result, textError: Self.crImageReaderError)
        let recovered = try await SensitiveDataDetector.resolveRegions(from: partial) { error in
            #expect(error as NSError == Self.crImageReaderError)
            return [shortened, another]
        }
        #expect(recovered == [hasFirstMatch ? original : shortened, another])
        let emptyRetry = try await SensitiveDataDetector.resolveRegions(from: partial) { _ in [] }
        #expect(emptyRetry == first)
        do {
            let preserved = try await SensitiveDataDetector.resolveRegions(from: partial) { _ in
                throw URLError(.cannotDecodeContentData)
            }
            #expect(hasFirstMatch)
            #expect(preserved == [original])
        } catch let error as URLError {
            #expect(!hasFirstMatch)
            #expect(error.code == .cannotDecodeContentData)
        }

        let interrupted = VisionImagePartialAnalysisResult(result: result, textError: CancellationError())
        await #expect(throws: CancellationError.self) {
            try await SensitiveDataDetector.resolveRegions(from: interrupted) { _ in
                Issue.record("A cancelled scan must not attempt recovery")
                return []
            }
        }
        await #expect(throws: CancellationError.self) {
            try await SensitiveDataDetector.resolveRegions(from: partial) { _ in throw CancellationError() }
        }
        let cancelled = Task {
            try await SensitiveDataDetector.resolveRegions(from: partial) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                throw Self.crImageReaderError
            }
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test("Requests and cancellation state deallocate cleanly without retain cycles")
    func noRetainCyclesAfterAnalyze() async throws {
        let image = try Self.makeCompositeImage(width: 128, height: 128)
        let probe = WeakMultiVisionProbe()

        _ = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: VisionImageAnalysisOptions(includeText: true, includeBarcodes: true),
            onRequestsCreated: { requests, state in
                probe.record(requests: requests, state: state)
            },
            performRequests: { _, _ in }
        )

        #expect(await probe.waitForDeallocation())
    }

    @Test("Benchmark separate versus shared whole-image reads on a 5K capture")
    func benchmark5KMultiPassVsSinglePass() async throws {
        // Real 5K Retina canvas (5120x2880 = ~59 MB uncompressed RGBA)
        let image5K = try Self.makeCompositeImage(width: 5120, height: 2880)

        // Warmup Vision models
        _ = try await VisionImageAnalyzer.analyze(
            image: image5K,
            options: VisionImageAnalysisOptions(
                includeText: true,
                includeBarcodes: true,
                includeSensitiveData: true,
                languages: ["en-US"],
                level: .accurate
            )
        )

        let iterations = 3

        // Three separate analyses, including two OCR reads.
        var before3Total = 0
        let before3Ms = try await measureMedianMicroseconds(warmup: 0, iterations: iterations) {
            let text = try await TextRecognizer.recognize(image: image5K, languages: ["en-US"], level: .accurate, detectURLs: true)
            let qr = try await BarcodeRecognizer.detectQRCodes(in: image5K)
            let sensitive = try await SensitiveDataDetector.detectRegions(in: image5K, languages: ["en-US"], level: .accurate)
            before3Total += text.count + qr.count + sensitive.count
        } / 1000.0

        // Share the full image and all text tiles across the three results.
        var after3Total = 0
        let after3Ms = try await measureMedianMicroseconds(warmup: 0, iterations: iterations) {
            let unified = try await VisionImageAnalyzer.analyze(
                image: image5K,
                options: VisionImageAnalysisOptions(
                    includeText: true,
                    includeBarcodes: true,
                    includeSensitiveData: true,
                    detectURLs: true,
                    languages: ["en-US"],
                    level: .accurate,
                    usesLanguageCorrection: false
                )
            )
            after3Total += unified.textRegions.count + unified.barcodeRegions.count + unified.sensitiveRegions.count
        } / 1000.0

        // Separate text and barcode reads.
        let before2Ms = try await measureMedianMicroseconds(warmup: 0, iterations: iterations) {
            async let qr = BarcodeRecognizer.detectQRCodes(in: image5K)
            let text = try await TextRecognizer.recognize(image: image5K, languages: ["en-US"], level: .accurate, detectURLs: true)
            blackBox(try await qr.count + text.count)
        } / 1000.0

        // Share the 5K source image between text and barcode requests.
        let after2Ms = try await measureMedianMicroseconds(warmup: 0, iterations: iterations) {
            let unified = try await VisionImageAnalyzer.analyze(
                image: image5K,
                options: VisionImageAnalysisOptions(
                    includeText: true,
                    includeBarcodes: true,
                    includeSensitiveData: false,
                    detectURLs: true,
                    languages: ["en-US"],
                    level: .accurate
                )
            )
            blackBox(unified.textRegions.count + unified.barcodeRegions.count)
        } / 1000.0

        print(String(format: "[BENCH][OCRKit][5K Unified 3-in-1 (OCR+QR+Redact)] separate=%.2f ms vs combined=%.2f ms (%.2fx speedup)", before3Ms, after3Ms, before3Ms / max(after3Ms, 0.001)))
        print(String(format: "[BENCH][OCRKit][5K Unified 2-in-1 (OCR+QR)]        separate=%.2f ms vs combined=%.2f ms (%.2fx speedup)", before2Ms, after2Ms, before2Ms / max(after2Ms, 0.001)))
        #expect(before3Total > 0 && after3Total > 0)
        #expect(after3Ms < before3Ms)
    }
}

private final class WeakMultiVisionProbe: @unchecked Sendable {
    private struct WeakBox { weak var req: VNRequest? }
    private let lock = NSLock()
    private var requests: [WeakBox] = []
    private weak var state: VisionRequestCancellationState?

    func record(requests: [VNRequest], state: VisionRequestCancellationState) {
        lock.withLock {
            self.requests = requests.map { WeakBox(req: $0) }
            self.state = state
        }
    }

    var isDeallocated: Bool {
        lock.withLock {
            requests.allSatisfy { $0.req == nil } && state == nil
        }
    }

    func waitForDeallocation(timeout: Duration = .seconds(2)) async -> Bool {
        (try? await waitUntil(timeout: timeout) { self.isDeallocated }) ?? isDeallocated
    }
}
