import CapsoTestSupport
import CoreGraphics
import CoreText
import Foundation
import os
import Testing
import Vision
@testable import OCRKit

@Suite("Large screenshot recognition", .serialized)
struct TiledTextRequestTests {
    private struct Line {
        let text: String
        let x: Int
        let y: Int
        var size: CGFloat = 24
        var degrees: CGFloat = 0
    }

    private func screenshot(width: Int, height: Int, lines: [Line]) throws -> CGImage {
        let context = try makeBitmapContext(width: width, height: height)
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for line in lines {
            let font = CTFontCreateWithName("Helvetica" as CFString, line.size, nil)
            let text = NSAttributedString(string: line.text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ])
            context.saveGState()
            context.translateBy(x: CGFloat(line.x), y: CGFloat(height - line.y))
            context.rotate(by: line.degrees * .pi / 180)
            context.textPosition = .zero
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
            context.restoreGState()
        }
        return try #require(context.makeImage())
    }

    @Test("A scrolling capture keeps identical lines at distinct positions in reading order")
    func scrollingCapture() async throws {
        let lines = (0..<24).map { Line(text: "Please confirm your order today", x: 60, y: 100 + $0 * 495) }
        let image = try screenshot(width: 900, height: 12000, lines: lines)
        let text = try await TextRecognizer.recognize(image: image, languages: ["en-US"])
        try #require(text.count == lines.count)
        for (region, line) in zip(text, lines) {
            #expect(region.text == line.text)
            #expect(abs(region.boundingBox.minX - CGFloat(line.x)) < 8)
            #expect(region.boundingBox.minY < CGFloat(line.y))
            #expect(region.boundingBox.maxY > CGFloat(line.y - 12))
        }
    }

    @Test("Repeated card numbers straddling a tile boundary have one box per row")
    func cardNumbers() async throws {
        let card = "4111 1111 1111 1111"
        let lines = (0..<50).map { Line(text: card, x: 1000 + 17 * $0, y: 60 + 41 * $0) }
        let image = try screenshot(width: 3456, height: 2234, lines: lines)
        let regions = try await SensitiveDataDetector.detectRegions(in: image, languages: ["en-US"])
        try #require(regions.count == lines.count)
        for (region, line) in zip(regions.sorted { $0.boundingBox.minY < $1.boundingBox.minY }, lines) {
            #expect(region.kind == .creditCard)
            #expect(region.matchedText == card)
            #expect(region.boundingBox.contains(CGPoint(x: line.x + 5, y: line.y - 9)))
        }
    }

    @Test("Slanted lines at a tile edge keep their separate baselines", arguments: [700, 1500])
    func slantedLines(column: Int) async throws {
        let lines = (0..<8).map { row in
            Line(text: "Please confirm order \(1000 + row) today", x: column + row * 11, y: 900 + row * 40, degrees: 15)
        }
        let image = try screenshot(width: 3456, height: 2234, lines: lines)
        let regions = try await TextRecognizer.recognize(image: image, languages: ["en-US"])
        #expect(regions.map(\.text) == lines.map(\.text))
    }

    @Test("A tile's sensitive substring box is in source pixels, excluding adjacent words")
    func sensitiveSubstring() async throws {
        let address = "harbor@example.org"
        let lines = (0..<5).map { row in
            Line(text: "Desk \(21 + row)  \(address)  message", x: 2070, y: 1350 + row * 125, size: 26)
        }
        let image = try screenshot(width: 3840, height: 2160, lines: lines)
        let analysis = try await VisionImageAnalyzer.analyze(
            image: image, options: .init(includeBarcodes: false, includeSensitiveData: true, usesLanguageCorrection: false)
        )
        let standalone = try await SensitiveDataDetector.detectRegions(in: image)
        #expect(analysis.sensitiveRegions == standalone)
        try #require(standalone.count == lines.count)
        for (region, line) in zip(standalone.sorted { $0.boundingBox.minY < $1.boundingBox.minY }, lines) {
            let text = NSAttributedString(string: line.text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, line.size, nil)
            ])
            let layout = CTLineCreateWithAttributedString(text)
            let range = (line.text as NSString).range(of: address)
            let left = CGFloat(line.x) + CTLineGetOffsetForStringIndex(layout, range.location, nil)
            let right = CGFloat(line.x) + CTLineGetOffsetForStringIndex(layout, NSMaxRange(range), nil)
            #expect(region.kind == .email)
            #expect(region.matchedText == address)
            #expect(region.boundingBox.contains(CGPoint(x: left + 2, y: CGFloat(line.y - 8))))
            #expect(region.boundingBox.contains(CGPoint(x: right - 2, y: CGFloat(line.y - 8))))
            #expect(region.boundingBox.minX > left - 16)
            #expect(region.boundingBox.maxX < right + 16)
        }
    }

    @Test("Continuous numeric email prefixes survive and a failed spacing check never loses the original mask")
    func conservativeEmailCoverage() async throws {
        let image = try screenshot(width: 3000, height: 2150, lines: [
            Line(text: "24harbor@example.org", x: 2060, y: 1550, size: 26),
            Line(text: "Desk 24  harbor@example.org  message", x: 2060, y: 1700, size: 26),
        ])
        let result = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: .init(includeText: false, includeBarcodes: false, includeSensitiveData: true, usesLanguageCorrection: false),
            allowsFastFallback: { false },
            performRequests: { input, batch in
                let request = try #require(batch.first as? VNRecognizeTextRequest)
                if request.usesLanguageCorrection { throw NSError(domain: "SpacingCheck", code: 1) }
                try VNImageRequestHandler(cgImage: input, options: [:]).perform(batch)
            }
        )
        #expect(result.textError == nil)
        let masks = result.result.sensitiveRegions.sorted { $0.boundingBox.minY < $1.boundingBox.minY }
        try #require(masks.count == 2)
        #expect(masks[0].matchedText == "24harbor@example.org")
        #expect(masks[0].boundingBox.contains(CGPoint(x: 2063, y: 1540)))
        #expect(masks[1].matchedText.contains("harbor@example.org"))
        #expect(masks[1].boundingBox.contains(CGPoint(x: 2175, y: 1690)))
        #expect(masks[1].boundingBox.contains(CGPoint(x: 2408, y: 1690)))
    }

    @Test("A large fast request, QR-only read, and small accurate read each use a single batch")
    func skipRefinement() async throws {
        let large = try screenshot(width: 3000, height: 1500, lines: [Line(text: "Sample", x: 2100, y: 950)])
        let small = try screenshot(width: 900, height: 240, lines: [Line(text: "Sample", x: 60, y: 90)])
        let heading = try screenshot(width: 1550, height: 500, lines: [Line(text: "Sample", x: 60, y: 180, size: 76)])
        for (image, options) in [
            (heading, VisionImageAnalysisOptions(includeBarcodes: false)),
            (large, VisionImageAnalysisOptions(includeBarcodes: false, level: .fast)),
            (large, VisionImageAnalysisOptions(includeText: false)),
            (small, VisionImageAnalysisOptions(includeSensitiveData: true)),
        ] {
            let calls = OSAllocatedUnfairLock(initialState: 0)
            _ = try await VisionImageAnalyzer.analyzeBestEffort(
                image: image, options: options,
                performRequests: { input, requests in
                    calls.withLock { $0 += 1 }
                    #expect(input === image)
                    #expect(requests.count == (options.includeText && options.includeBarcodes ? 2 : 1))
                    try VNImageRequestHandler(cgImage: input, options: [:]).perform(requests)
                }
            )
            #expect(calls.withLock { $0 } == 1)
        }
    }

    @Test("Cancelling in the first tile stops further reads and returns the only permit")
    func cancelInTile() async throws {
        let image = try screenshot(width: 3300, height: 800, lines: [
            Line(text: "First", x: 40, y: 60), Line(text: "Last", x: 3100, y: 120)
        ])
        let limiter = VisionConcurrencyLimiter(maxConcurrent: 1)
        let inTile = AsyncSignal()
        let resumeRead = DispatchSemaphore(value: 0)
        defer { resumeRead.signal() }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let task = Task {
            try await VisionImageAnalyzer.analyzeBestEffort(
                image: image, options: .init(includeBarcodes: false), limiter: limiter,
                performRequests: { input, _ in
                    calls.withLock { $0 += 1 }
                    if input.width < image.width {
                        inTile.signal()
                        _ = resumeRead.wait(timeout: .now() + 5)
                    }
                }
            )
        }
        try #require(try await inTile.wait(timeout: .seconds(5)))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        resumeRead.signal()
        let next = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image, options: .init(includeBarcodes: false, level: .fast), limiter: limiter, performRequests: { _, _ in }
        )
        #expect(next.textError == nil)
        #expect(calls.withLock { $0 } == 2)
    }

    @Test("When a tile misses a line, keep the original read without duplicating the other lines")
    func wholeImageRecovery() async throws {
        let lines = [
            Line(text: "First sample", x: 80, y: 120, size: 48),
            Line(text: "Last sample", x: 2190, y: 320, size: 48),
        ]
        let image = try screenshot(width: 2600, height: 600, lines: lines)
        let result = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image, options: .init(includeBarcodes: false, languages: ["en-US"]),
            performRequests: { input, batch in
                // The final tile reports no observations even though the first pass read both rows.
                if input.width >= 1200 { try VNImageRequestHandler(cgImage: input, options: [:]).perform(batch) }
            }
        )
        #expect(result.textError == nil)
        #expect(result.result.textRegions.map(\.text) == lines.map(\.text))
    }

    @Test("A first-pass line can unite neighboring fragments but not two nearby columns or rows")
    func keepColumnBreaks() {
        let regions = [
            TextRegion(text: "Visit", boundingBox: CGRect(x: 30, y: 62, width: 44, height: 14), confidence: 1),
            TextRegion(text: "https://example.org", boundingBox: CGRect(x: 78, y: 60, width: 172, height: 17),
                       confidence: 0.9, isURL: true),
            TextRegion(text: "Today", boundingBox: CGRect(x: 254, y: 60, width: 48, height: 17), confidence: 1),
            TextRegion(text: "Tomorrow", boundingBox: CGRect(x: 30, y: 89, width: 80, height: 17), confidence: 1),
        ]
        let originals = [CGRect(x: 28, y: 59, width: 222, height: 20), regions[2].boundingBox, regions[3].boundingBox]
        let result = TextRecognizer.rejoinFragments(regions, within: originals)
        #expect(result.map(\.text) == ["Visit https://example.org", "Today", "Tomorrow"])
        #expect(result.first?.isURL == true)
        #expect(result.first?.boundingBox == CGRect(x: 30, y: 60, width: 220, height: 17))
    }

    @Test("Large mixed-script images keep long lines, wrapped URL rows and the Detect Links preference")
    func multilingualLinks() async throws {
        let heading = "The morning train leaves the city station and crosses the river on the way to the harbor"
        let lines = [
            Line(text: heading, x: 90, y: 90, size: 54),
            Line(text: "春天的花园里有蓝色的椅子", x: 2180, y: 650),
            Line(text: "https://example.org/calendar/", x: 1040, y: 1190),
            Line(text: "summer/guide", x: 1040, y: 1224),
            Line(text: "https://example.org/help", x: 3060, y: 1790),
        ]
        let image = try screenshot(width: 3840, height: 2160, lines: lines)
        let joint = try await VisionImageAnalyzer.analyze(image: image)
        let withoutLinks = try await TextRecognizer.recognize(image: image, detectURLs: false)
        #expect(joint.textRegions.map(\.text) == lines.map(\.text))
        #expect(joint.textRegions.map(\.isURL) == [false, false, true, false, true])
        #expect(withoutLinks.map(\.text) == joint.textRegions.map(\.text))
        #expect(withoutLinks.allSatisfy { !$0.isURL })
        let longLine = try #require(joint.textRegions.first)
        #expect(longLine.boundingBox.width > 2000)
    }
}
