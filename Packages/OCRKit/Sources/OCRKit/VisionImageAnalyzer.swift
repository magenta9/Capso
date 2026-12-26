// Packages/OCRKit/Sources/OCRKit/VisionImageAnalyzer.swift

import CoreGraphics
import Foundation
import os
import Vision

private let logger = Logger(subsystem: "com.awesomemacapps.capso", category: "OCRKit")

/// Analyses to perform together on one source image.
public struct VisionImageAnalysisOptions: Sendable, Equatable {
    /// Extract sorted OCR text regions (`[TextRegion]`).
    public var includeText: Bool
    /// Detect QR barcodes (`[TextRegion]` with `isQRCode == true`) in the same `VNImageRequestHandler` pass.
    public var includeBarcodes: Bool
    /// Extract exact-box sensitive data regions (`[SensitiveRegion]`) reusing the same `VNRecognizedTextObservation`s.
    public var includeSensitiveData: Bool
    /// Mark HTTP/HTTPS URLs on recognized `TextRegion`s.
    public var detectURLs: Bool
    /// Optional explicit BCP-47 languages for text recognition (`nil` enables automatic detection).
    public var languages: [String]?
    /// Text recognition accuracy level (`.accurate` automatically falls back to `.fast` on degraded ANE when supported).
    public var level: RecognitionLevel
    /// Enables Vision language correction for OCR text. Set `false` for sensitive-data-only scans so keys/tokens stay verbatim.
    public var usesLanguageCorrection: Bool
    /// Dispatch queue QoS used for the blocking `VNImageRequestHandler.perform(_:)` call.
    public var qos: DispatchQoS.QoSClass

    public init(
        includeText: Bool = true,
        includeBarcodes: Bool = true,
        includeSensitiveData: Bool = false,
        detectURLs: Bool = true,
        languages: [String]? = nil,
        level: RecognitionLevel = .accurate,
        usesLanguageCorrection: Bool = true,
        qos: DispatchQoS.QoSClass = .userInitiated
    ) {
        self.includeText = includeText
        self.includeBarcodes = includeBarcodes
        self.includeSensitiveData = includeSensitiveData
        self.detectURLs = detectURLs
        self.languages = languages
        self.level = level
        self.usesLanguageCorrection = usesLanguageCorrection
        self.qos = qos
    }

    public static let `default` = VisionImageAnalysisOptions()
}

/// Combined result produced by `VisionImageAnalyzer`.
public struct VisionImageAnalysisResult: Sendable {
    public let textRegions: [TextRegion]
    public let barcodeRegions: [TextRegion]
    public let sensitiveRegions: [SensitiveRegion]

    public static let empty = VisionImageAnalysisResult(
        textRegions: [],
        barcodeRegions: [],
        sensitiveRegions: []
    )

    public init(
        textRegions: [TextRegion],
        barcodeRegions: [TextRegion],
        sensitiveRegions: [SensitiveRegion]
    ) {
        self.textRegions = textRegions
        self.barcodeRegions = barcodeRegions
        self.sensitiveRegions = sensitiveRegions
    }
}

/// Outcome of `VisionImageAnalyzer.analyzeBestEffort(image:options:)`, preserving barcode
/// results even when text recognition fails (e.g. degraded ANE `CRImageReaderError`) so
/// callers can invoke process-fallback recovery for text without re-scanning barcodes.
public struct VisionImagePartialAnalysisResult: Sendable {
    public let result: VisionImageAnalysisResult
    public let textError: (any Error)?
    public let barcodeError: (any Error)?
    /// A successful first read when a later tile failed. Keep it separate from
    /// the requested result so callers can still retry the failed analysis.
    public let textBeforeTileFailure: [TextRegion]

    public init(
        result: VisionImageAnalysisResult,
        textError: (any Error)? = nil,
        barcodeError: (any Error)? = nil,
        textBeforeTileFailure: [TextRegion] = []
    ) {
        self.result = result
        self.textError = textError
        self.barcodeError = barcodeError
        self.textBeforeTileFailure = textBeforeTileFailure
    }
}

/// Text and QR detection share a whole-image read. Only accurate OCR on large
/// images can require extra tiles, also shared with sensitive text detection.
public enum VisionImageAnalyzer {
    /// Throws if text recognition fails (after optional `.fast` fallback), or if barcode detection
    /// was the only requested analysis and failed.
    public static func analyze(
        image: CGImage,
        options: VisionImageAnalysisOptions = .default
    ) async throws -> VisionImageAnalysisResult {
        let partial = try await analyzeBestEffort(image: image, options: options)
        if let textError = partial.textError {
            throw textError
        }
        if !options.includeText && !options.includeSensitiveData, let barcodeError = partial.barcodeError {
            throw barcodeError
        }
        return partial.result
    }

    /// Preserves QR reads and all observed sensitive matches even when a later tile fails.
    public static func analyzeBestEffort(
        image: CGImage,
        options: VisionImageAnalysisOptions = .default
    ) async throws -> VisionImagePartialAnalysisResult {
        try await analyzeBestEffort(
            image: image,
            options: options,
            limiter: TextRecognizer.visionConcurrencyLimiter,
            allowsFastFallback: TextRecognizer.fastReadsPreferredLanguages,
            onRequestsCreated: nil,
            performRequests: nil
        )
    }

    static func analyzeBestEffort(
        image: CGImage,
        options: VisionImageAnalysisOptions,
        limiter: VisionConcurrencyLimiter = TextRecognizer.visionConcurrencyLimiter,
        allowsFastFallback: @escaping @Sendable () -> Bool = TextRecognizer.fastReadsPreferredLanguages,
        onRequestsCreated: (@Sendable ([VNRequest], VisionRequestCancellationState) -> Void)? = nil,
        performRequests: (@Sendable (CGImage, [VNRequest]) throws -> Void)? = nil
    ) async throws -> VisionImagePartialAnalysisResult {
        try Task.checkCancellation()

        guard options.includeText || options.includeSensitiveData || options.includeBarcodes else {
            return VisionImagePartialAnalysisResult(result: .empty)
        }

        // Hold a single permit until the blocking Vision call has drained, even if
        // cancellation has already resumed the caller. Tiles run serially under it.
        let permit = try await limiter.acquire()
        let cancellation = VisionRequestCancellationState()
        let reader = Reader(
            options: options, cancellation: cancellation, allowsFastFallback: allowsFastFallback,
            onRequestsCreated: onRequestsCreated, performRequests: performRequests
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let oneShot = OneShotContinuation(continuation)
                guard cancellation.attach(cancelContinuation: {
                    oneShot.resume(throwing: CancellationError())
                }) else {
                    permit.release()
                    oneShot.resume(throwing: CancellationError())
                    return
                }
                DispatchQueue.global(qos: options.qos).async {
                    defer {
                        cancellation.detach()
                        permit.release()
                    }
                    do {
                        oneShot.resume(returning: try reader.analyze(image))
                    } catch {
                        oneShot.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private struct Batch {
        var text: [VNRecognizedTextObservation] = []
        var codes: [VNBarcodeObservation] = []
        var textError: (any Error)?
        var barcodeError: (any Error)?
        var usedFastFallback = false
    }

    private struct Reader: Sendable {
        let options: VisionImageAnalysisOptions
        let cancellation: VisionRequestCancellationState
        let allowsFastFallback: @Sendable () -> Bool
        let onRequestsCreated: (@Sendable ([VNRequest], VisionRequestCancellationState) -> Void)?
        let performRequests: (@Sendable (CGImage, [VNRequest]) throws -> Void)?

        func analyze(_ image: CGImage) throws -> VisionImagePartialAnalysisResult {
            let size = CGSize(width: image.width, height: image.height)
            var batch = try autoreleasepool { try read(image, includeBarcodes: options.includeBarcodes) }
            let bounds = CGRect(origin: .zero, size: size)
            let whole = batch.text.map { RecognizedLine(observation: $0, tile: bounds) }
            var tiles: TiledTextRequest.Reading?
            var textBeforeTileFailure: [TextRegion] = []
            if batch.textError == nil, options.includeText || options.includeSensitiveData,
               options.level == .accurate, !batch.usedFastFallback {
                tiles = try TiledTextRequest.readTiles(for: whole, in: image, cancellation: cancellation) { tile in
                    let result = try read(tile, includeBarcodes: false)
                    if let error = result.textError { throw error }
                    if result.usedFastFallback { batch.usedFastFallback = true }
                    return result.text
                }
                if let error = tiles?.error {
                    batch.textError = error
                    if options.includeText {
                        textBeforeTileFailure = TextRecognizer.regions(from: whole, detectURLs: options.detectURLs)
                    }
                }
            }

            var text: [TextRegion] = []
            if batch.textError == nil, options.includeText {
                text = TextRecognizer.regions(from: whole, tiles: tiles?.lines, detectURLs: options.detectURLs)
            }
            var sensitive: [SensitiveRegion] = []
            if options.includeSensitiveData {
                let recordRefinements = !options.usesLanguageCorrection && !batch.usedFastFallback
                if let tiles, tiles.error != nil {
                    sensitive = SensitiveDataDetector.unmergedRegions(from: whole + tiles.lines, imageSize: size)
                } else {
                    sensitive = SensitiveDataDetector.detectRegions(
                        from: whole, tiles: tiles?.lines, imageSize: size, recordRefinements: recordRefinements
                    )
                }
                if !options.usesLanguageCorrection, tiles != nil, batch.textError == nil {
                    sensitive = try SensitiveDataDetector.verifyEmailBoundaries(
                        sensitive, in: image, recordRefinements: recordRefinements
                    ) { crop in
                        try autoreleasepool { try read(crop, includeBarcodes: false, correctingSpacing: true).text }
                    }
                }
            }
            let result = VisionImageAnalysisResult(
                textRegions: text,
                barcodeRegions: BarcodeRecognizer.regions(from: batch.codes, imageSize: size),
                sensitiveRegions: sensitive
            )
            return VisionImagePartialAnalysisResult(
                result: result, textError: batch.textError, barcodeError: batch.barcodeError,
                textBeforeTileFailure: textBeforeTileFailure
            )
        }

        /// One handler per image, including retries, so an error never re-uploads
        /// the entire source or repeats a successful barcode request.
        private func read(_ image: CGImage, includeBarcodes: Bool, correctingSpacing: Bool = false) throws -> Batch {
            if cancellation.isCancelled { throw CancellationError() }
            var options = self.options
            if correctingSpacing { options.usesLanguageCorrection = true }
            let handler = performRequests == nil ? VNImageRequestHandler(cgImage: image, options: [:]) : nil
            func perform(_ requests: [VNRequest]) throws {
                guard cancellation.updateRequests(requests) else { throw CancellationError() }
                if let performRequests {
                    try performRequests(image, requests)
                } else {
                    try handler?.perform(requests)
                }
            }

            let barcodeFailure = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
            let textFailure = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
            var requests: [VNRequest] = []
            var barcode: VNDetectBarcodesRequest?
            var text: VNRecognizeTextRequest?
            if includeBarcodes {
                // QR first, so a degraded text model can still yield barcodes.
                let request = VNDetectBarcodesRequest { _, error in
                    if let error { barcodeFailure.withLock { $0 = error } }
                }
                request.symbologies = [.qr]
                barcode = request
                requests.append(request)
            }
            if options.includeText || options.includeSensitiveData {
                let request = makeTextRequest(options: options, level: options.level) { _, error in
                    if let error { textFailure.withLock { $0 = error } }
                }
                text = request
                requests.append(request)
            }
            onRequestsCreated?(requests, cancellation)

            var batch = Batch()
            do {
                try perform(requests)
            } catch {
                if cancellation.isCancelled || error is CancellationError { throw CancellationError() }
                if let text {
                    if barcodeFailure.withLock({ $0 }) != nil, textFailure.withLock({ $0 }) == nil {
                        // A barcode error may have interrupted the batch before text started.
                        if text.results == nil {
                            do {
                                try perform([text])
                            } catch {
                                batch.textError = error
                            }
                        }
                    } else {
                        batch.textError = error
                    }
                } else {
                    batch.barcodeError = error
                }
            }
            batch.barcodeError = barcodeFailure.withLock { $0 } ?? batch.barcodeError
            batch.textError = textFailure.withLock { $0 } ?? batch.textError
            if batch.barcodeError == nil { batch.codes = barcode?.results ?? [] }
            if batch.textError == nil { batch.text = text?.results ?? [] }
            if cancellation.isCancelled || batch.textError is CancellationError { throw CancellationError() }

            if batch.textError != nil, !correctingSpacing, options.level == .accurate, allowsFastFallback(),
               TextRecognizer.fastSupports(options.languages ?? []) {
                logger.warning("Accurate OCR failed, retrying at fast level")
                let failure = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
                let fast = makeTextRequest(options: options, level: .fast) { _, error in
                    if let error { failure.withLock { $0 = error } }
                }
                do {
                    try perform([fast])
                    if let error = failure.withLock({ $0 }) { throw error }
                    batch.text = fast.results ?? []
                    batch.textError = nil
                    batch.usedFastFallback = true
                } catch {
                    if cancellation.isCancelled || error is CancellationError { throw CancellationError() }
                    // Keep the accurate error for the app's process fallback.
                }
            }
            if cancellation.isCancelled { throw CancellationError() }
            return batch
        }
    }

    private static func makeTextRequest(
        options: VisionImageAnalysisOptions,
        level: RecognitionLevel,
        completionHandler: VNRequestCompletionHandler? = nil
    ) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest(completionHandler: completionHandler)
        request.recognitionLevel = level == .fast ? .fast : .accurate
        if let languages = options.languages {
            request.recognitionLanguages = languages
        }
        request.automaticallyDetectsLanguage = options.languages == nil
        request.usesLanguageCorrection = options.usesLanguageCorrection
        return request
    }
}
