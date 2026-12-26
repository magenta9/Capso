// Packages/OCRKit/Sources/OCRKit/TextRecognizer.swift
import Foundation
import CoreGraphics
import CoreText
import os
import Vision

/// Recognition accuracy level.
public enum RecognitionLevel: Sendable {
    case fast
    case accurate
}

/// Core OCR engine using Apple Vision framework.
public enum TextRecognizer {

    /// Recognize text regions in a CGImage.
    /// Returns regions sorted top-to-bottom, left-to-right.
    /// Bounding boxes are in image coordinates (top-left origin, pixel dimensions).
    ///
    /// The `.accurate` level runs Vision's neural network on the Apple Neural
    /// Engine. When that system runtime is degraded — a macOS-wide condition
    /// that shows up as `E5RT … Code: 13` in the unified log — every accurate
    /// request fails with `TextRecognition.CRImageReaderError error 1`, while
    /// the `.fast` level (no neural network) keeps working. Rather than fail
    /// the whole capture, fall back to `.fast` for that call — but only when
    /// `.fast` supports the user's languages, since it turns CJK into garbage.
    public static func recognize(
        image: CGImage,
        languages: [String]? = nil,
        level: RecognitionLevel = .accurate,
        detectURLs: Bool = true
    ) async throws -> [TextRegion] {
        try await recognize(
            image: image,
            languages: languages,
            level: level,
            detectURLs: detectURLs,
            qos: .userInitiated
        )
    }

    /// Recognize text regions using an explicit DispatchQoS for the Vision work queue.
    public static func recognize(
        image: CGImage,
        languages: [String]? = nil,
        level: RecognitionLevel = .accurate,
        detectURLs: Bool = true,
        qos: DispatchQoS.QoSClass
    ) async throws -> [TextRegion] {
        try await VisionImageAnalyzer.analyze(
            image: image,
            options: .init(includeBarcodes: false, detectURLs: detectURLs, languages: languages, level: level, qos: qos)
        ).textRegions
    }

    static func fastReadsPreferredLanguages() -> Bool {
        let languages = preferredRecognitionLanguages(in: .standard, preferred: Locale.preferredLanguages)
        return fastSupports(languages)
    }

    /// The app's interface language can prepend an unrelated script to Locale.preferredLanguages.
    static func preferredRecognitionLanguages(in defaults: UserDefaults, preferred: [String]) -> [String] {
        let domain = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        guard let app = defaults.persistentDomain(forName: domain)?["AppleLanguages"] as? [String], !app.isEmpty,
              let system = defaults.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String],
              !system.isEmpty else { return preferred }
        return system
    }

    /// True when every preferred language is one the `.fast` level can read.
    static func fastSupports(_ preferredLanguages: [String], fastLanguages: [String] = cachedFastLanguages) -> Bool {
        let supported = Set(fastLanguages.compactMap { Locale.Language(identifier: $0).languageCode })
        return preferredLanguages.allSatisfy { identifier in
            Locale.Language(identifier: identifier).languageCode.map(supported.contains) ?? false
        }
    }

    /// Fast pure-Swift UTF-8 check equivalent to `https?://[^\s]+` (case-insensitive).
    static func containsHTTPURL(_ text: String) -> Bool {
        if let found = text.utf8.withContiguousStorageIfAvailable({ containsHTTPURLUTF8($0, in: text) }) {
            return found
        }
        var copy = text
        return copy.withUTF8 { containsHTTPURLUTF8($0, in: text) }
    }

    private static func containsHTTPURLUTF8(_ buf: UnsafeBufferPointer<UInt8>, in text: String) -> Bool {
        let n = buf.count
        // Minimum match: "http://x" (8 bytes)
        guard n >= 8, let base = buf.baseAddress else { return false }

        var i = 0
        let limit = n - 7
        while i < limit {
            let b = base[i]
            if b == 0x68 || b == 0x48 { // 'h' or 'H'
                let b1 = base[i + 1]
                let b2 = base[i + 2]
                let b3 = base[i + 3]
                if (b1 == 0x74 || b1 == 0x54)
                    && (b2 == 0x74 || b2 == 0x54)
                    && (b3 == 0x70 || b3 == 0x50) {
                    var afterScheme = i + 4
                    if afterScheme < n && (base[afterScheme] == 0x73 || base[afterScheme] == 0x53) {
                        afterScheme &+= 1
                    }
                    if afterScheme + 3 < n
                        && base[afterScheme] == 0x3A // ':'
                        && base[afterScheme + 1] == 0x2F // '/'
                        && base[afterScheme + 2] == 0x2F { // '/'
                        let nextByte = base[afterScheme + 3]
                        if nextByte < 0x80 {
                            // ASCII non-whitespace: printable 0x21...0x7E or non-whitespace control char
                            if nextByte != 0x20 && nextByte != 0x09 && nextByte != 0x0A
                                && nextByte != 0x0D && nextByte != 0x0B && nextByte != 0x0C {
                                return true
                            }
                        } else {
                            // Non-ASCII scalar immediately after "://" — check Unicode whitespace property.
                            let utf8Idx = text.utf8.index(text.utf8.startIndex, offsetBy: afterScheme + 3)
                            if let scalar = text.unicodeScalars[utf8Idx...].first,
                               !scalar.properties.isWhitespace {
                                return true
                            }
                        }
                    }
                }
            }
            i &+= 1
        }
        return false
    }

    private static let cachedFastLanguages: [String] = {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        return (try? request.supportedRecognitionLanguages()) ?? []
    }()

    static let visionConcurrencyLimiter = VisionConcurrencyLimiter(maxConcurrent: 2)

    static func regions(
        from whole: [RecognizedLine], tiles: [RecognizedLine]? = nil, detectURLs: Bool
    ) -> [TextRegion] {
        let lines = tiles.map { TiledTextRequest.reconcile($0, with: whole) } ?? whole
        var regions: [TextRegion] = []
        regions.reserveCapacity(lines.count)
        for line in lines {
            guard let candidate = line.observation.topCandidates(1).first else { continue }
            let text = candidate.string
            regions.append(TextRegion(
                text: text,
                boundingBox: line.box,
                confidence: candidate.confidence,
                isURL: detectURLs && containsHTTPURL(text)
            ))
        }
        let ordered = sortTopToBottomLeftToRight(regions, rowTolerance: 10)
        guard tiles != nil, !whole.isEmpty else { return ordered }
        return rejoinFragments(ordered, within: whole.map { $0.outline() })
    }

    /// A more detailed read sometimes splits a short phrase at a space. Only
    /// rejoin close neighbors on the same baseline within one original line.
    static func rejoinFragments(_ rows: [TextRegion], within originals: [CGPath]) -> [TextRegion] {
        var result: [TextRegion] = []
        for row in rows {
            let next = row.boundingBox
            guard let previous = result.last else {
                result.append(row)
                continue
            }
            let first = previous.boundingBox
            let height = min(first.height, next.height)
            let gap = next.minX - first.maxX
            let left = CGPoint(x: first.midX, y: first.midY)
            let right = CGPoint(x: next.midX, y: next.midY)
            guard gap >= 0, gap <= 0.6 * height, abs(first.midY - next.midY) < height / 4,
                  originals.contains(where: { $0.contains(left) && $0.contains(right) }) else {
                result.append(row)
                continue
            }
            result[result.count - 1] = TextRegion(
                text: previous.text + " " + row.text, boundingBox: first.union(next),
                confidence: min(previous.confidence, row.confidence), isURL: previous.isURL || row.isURL
            )
        }
        return result
    }

    /// Converts Vision's bottom-left normalized coords to top-left image coords.
    static func pixelRect(fromVision box: CGRect, imageSize: CGSize) -> CGRect {
        CGRect(
            x: box.origin.x * imageSize.width,
            y: (1 - box.origin.y - box.height) * imageSize.height,
            width: box.width * imageSize.width,
            height: box.height * imageSize.height
        )
    }

    static func sortTopToBottomLeftToRight(
        _ regions: [TextRegion],
        rowTolerance: CGFloat
    ) -> [TextRegion] {
        let count = regions.count
        guard count > 1 else { return regions }

        // Sort lightweight POD (minY, minX, index) tuples to avoid swapping 72-byte
        // TextRegion structs with ARC-managed Strings during O(N log N) comparisons.
        struct SortEntry {
            let minY: CGFloat
            let minX: CGFloat
            let index: Int
        }

        var entries: [SortEntry] = []
        entries.reserveCapacity(count)
        for i in 0..<count {
            let box = regions[i].boundingBox
            entries.append(SortEntry(minY: box.minY, minX: box.minX, index: i))
        }

        entries.sort {
            if $0.minY != $1.minY { return $0.minY < $1.minY }
            return $0.minX < $1.minX
        }

        var rowStart = 0
        while rowStart < count {
            let anchorY = entries[rowStart].minY
            var rowEnd = rowStart + 1
            while rowEnd < count && (entries[rowEnd].minY - anchorY) < rowTolerance {
                rowEnd &+= 1
            }
            if rowEnd - rowStart > 1 {
                entries[rowStart..<rowEnd].sort { $0.minX < $1.minX }
            }
            rowStart = rowEnd
        }

        var ordered: [TextRegion] = []
        ordered.reserveCapacity(count)
        for i in 0..<count {
            ordered.append(regions[entries[i].index])
        }
        return ordered
    }

    /// Some Vision builds can perform only the first accurate read in a process.
    /// Each preparation helper submits all its scripts together in that read.
    public static func prewarm() async -> Bool {
        await prewarm(performRequests: nil)
    }

    static func prewarm(performRequests: (@Sendable (CGImage, [VNRequest]) throws -> Void)?) async -> Bool {
        let lines = await readSamples([
            "这是一行用于测试截图文字识别的中文",
            "The quick brown fox jumps over the lazy dog",
        ], performRequests: performRequests)
        return ["中文", "quick"].allSatisfy { word in
            lines.contains { $0.text.filter { !$0.isWhitespace }.contains(word) }
        }
    }

    /// Arabic/Thai and Devanagari use separate models. Neither blocks a capture.
    public static func prewarmOtherScripts() async {
        _ = await readSamples([
            "هذا سطر لاختبار التعرف على النص",
            "यह पाठ पहचान की जाँच के लिए एक पंक्ति है",
        ])
    }

    private static func readSamples(
        _ lines: [String],
        performRequests: (@Sendable (CGImage, [VNRequest]) throws -> Void)? = nil
    ) async -> [TextRegion] {
        guard !Task.isCancelled, let image = makePrewarmImage(lines),
              let analysis = try? await VisionImageAnalyzer.analyzeBestEffort(
                  image: image,
                  options: .init(includeBarcodes: false, detectURLs: false, qos: .utility),
                  allowsFastFallback: { false },
                  performRequests: performRequests
              ), analysis.textError == nil else { return [] }
        return analysis.result.textRegions
    }

    private static func makePrewarmImage(_ lines: [String]) -> CGImage? {
        let lineHeight = 60
        guard let context = CGContext(
            data: nil, width: 700, height: lineHeight * lines.count, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        let font = CTFontCreateWithName("PingFangSC-Regular" as CFString, 26, nil)
        for (index, text) in lines.reversed().enumerated() {
            let line = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ])
            context.textPosition = CGPoint(x: 20, y: 20 + index * lineHeight)
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
        }
        return context.makeImage()
    }
}

final class OneShotContinuation<Value: Sendable>: @unchecked Sendable {
    private let state: OSAllocatedUnfairLock<CheckedContinuation<Value, Error>?>

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.state = OSAllocatedUnfairLock(initialState: continuation)
    }

    @discardableResult
    func resume(returning value: Value) -> Bool {
        guard let continuation = takeContinuation() else { return false }
        continuation.resume(returning: value)
        return true
    }

    @discardableResult
    func resume(throwing error: Error) -> Bool {
        guard let continuation = takeContinuation() else { return false }
        continuation.resume(throwing: error)
        return true
    }

    private func takeContinuation() -> CheckedContinuation<Value, Error>? {
        state.withLock { continuation in
            let current = continuation
            continuation = nil
            return current
        }
    }
}

final class VisionRequestCancellationState: @unchecked Sendable {
    private struct WeakRequestBox {
        weak var request: VNRequest?
    }

    private struct State {
        var cancelled = false
        var requests: [WeakRequestBox] = []
        var cancelContinuation: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var isCancelled: Bool {
        state.withLockUnchecked { $0.cancelled }
    }

    func attach(cancelContinuation: @escaping @Sendable () -> Void) -> Bool {
        state.withLockUnchecked { s in
            guard !s.cancelled else { return false }
            s.cancelContinuation = cancelContinuation
            return true
        }
    }

    func updateRequests(_ requests: [VNRequest]) -> Bool {
        state.withLockUnchecked { s in
            guard !s.cancelled else { return false }
            s.requests = requests.map { WeakRequestBox(request: $0) }
            return true
        }
    }

    func detach() {
        state.withLockUnchecked { s in
            s.requests.removeAll(keepingCapacity: false)
            s.cancelContinuation = nil
        }
    }

    func cancel() {
        let (pendingRequests, pendingCancel): ([VNRequest], (@Sendable () -> Void)?) = state.withLockUnchecked { s in
            s.cancelled = true
            let currentRequests = s.requests.compactMap(\.request)
            let currentCancel = s.cancelContinuation
            s.requests.removeAll(keepingCapacity: false)
            s.cancelContinuation = nil
            return (currentRequests, currentCancel)
        }
        for req in pendingRequests {
            req.cancel()
        }
        pendingCancel?()
    }
}

/// Bounds concurrent Vision OCR executions to protect ANE/CPU memory and thread usage,
/// with immediate cancellation of queued waiters.
final class VisionConcurrencyLimiter: @unchecked Sendable {
    final class Permit: @unchecked Sendable {
        private let limiter: VisionConcurrencyLimiter
        private let released = OSAllocatedUnfairLock(initialState: false)

        init(limiter: VisionConcurrencyLimiter) {
            self.limiter = limiter
        }

        func release() {
            let shouldRelease = released.withLock { alreadyReleased -> Bool in
                guard !alreadyReleased else { return false }
                alreadyReleased = true
                return true
            }
            if shouldRelease {
                limiter.releasePermit()
            }
        }

        deinit {
            release()
        }
    }

    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Permit, Error>
    }

    private struct State {
        var activeCount = 0
        var peakActiveCount = 0
        var nextWaiterID: UInt64 = 0
        var waiters: [Waiter] = []
        var waiterHead = 0
    }

    let maxConcurrent: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(maxConcurrent: Int = 2) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    var peakConcurrentCount: Int {
        state.withLock { $0.peakActiveCount }
    }

    internal var debugQueuedWaiterCount: Int {
        state.withLock { $0.waiters.count - $0.waiterHead }
    }

    func acquire() async throws -> Permit {
        try Task.checkCancellation()
        let immediate: Permit? = state.withLock { s in
            guard s.activeCount < maxConcurrent else { return nil }
            s.activeCount += 1
            if s.activeCount > s.peakActiveCount {
                s.peakActiveCount = s.activeCount
            }
            return Permit(limiter: self)
        }
        if let immediate {
            return immediate
        }

        let waiterID: UInt64 = state.withLock { s in
            s.nextWaiterID &+= 1
            return s.nextWaiterID
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enum Decision {
                    case cancelled
                    case acquired(Permit)
                    case queued
                }
                let decision: Decision = state.withLock { s in
                    if Task.isCancelled {
                        return .cancelled
                    }
                    if s.activeCount < maxConcurrent {
                        s.activeCount += 1
                        if s.activeCount > s.peakActiveCount {
                            s.peakActiveCount = s.activeCount
                        }
                        return .acquired(Permit(limiter: self))
                    }
                    s.waiters.append(Waiter(id: waiterID, continuation: continuation))
                    return .queued
                }
                switch decision {
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                case .acquired(let permit):
                    continuation.resume(returning: permit)
                case .queued:
                    break
                }
            }
        } onCancel: {
            let cancelledWaiter: Waiter? = self.state.withLock { s in
                guard s.waiterHead < s.waiters.count,
                      let idx = s.waiters[s.waiterHead...].firstIndex(where: { $0.id == waiterID }) else { return nil }
                let removed = s.waiters.remove(at: idx)
                if s.waiterHead >= s.waiters.count {
                    s.waiters.removeAll(keepingCapacity: true)
                    s.waiterHead = 0
                }
                return removed
            }
            cancelledWaiter?.continuation.resume(throwing: CancellationError())
        }
    }

    fileprivate func releasePermit() {
        let nextWaiter: Waiter? = state.withLock { s in
            if s.waiterHead < s.waiters.count {
                let next = s.waiters[s.waiterHead]
                s.waiterHead += 1
                if s.waiterHead >= s.waiters.count {
                    s.waiters.removeAll(keepingCapacity: true)
                    s.waiterHead = 0
                } else if s.waiterHead >= 32 && s.waiterHead * 2 >= s.waiters.count {
                    s.waiters.removeFirst(s.waiterHead)
                    s.waiterHead = 0
                }
                return next
            }
            s.activeCount = max(0, s.activeCount - 1)
            return nil
        }
        if let nextWaiter {
            nextWaiter.continuation.resume(returning: Permit(limiter: self))
        }
    }
}
