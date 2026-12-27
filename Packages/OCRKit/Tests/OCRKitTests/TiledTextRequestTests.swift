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

    @Test("A split or truncated tile cannot discard the complete card or cover its neighboring words")
    func partialCardRows() async throws {
        let card = "4111 1111 1111 1111"
        let rows = [180, 445, 710]
        let image = try screenshot(width: 3000, height: 980, lines: rows.map {
            Line(text: "Pay  \(card)  now", x: 240, y: $0, size: 40)
        })
        // Keep the positions but make Vision report two fragments on the first row
        // and only one on the others, including a misread digit in the last.
        let partial = try screenshot(width: 2000, height: 980, lines: [
            Line(text: "Pay  4111 1111", x: 240, y: rows[0], size: 40),
            Line(text: "1111 1111  now", x: 543, y: rows[0], size: 40),
            Line(text: "Pay  4111 1111", x: 240, y: rows[1], size: 40),
            Line(text: "Pay  4111 1121", x: 240, y: rows[2], size: 40),
        ])
        let fragments = OSAllocatedUnfairLock(initialState: [String]())
        let analysis = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: .init(includeBarcodes: false, includeSensitiveData: true, usesLanguageCorrection: false),
            performRequests: { input, requests in
                let isTile = input.width < image.width
                try VNImageRequestHandler(cgImage: isTile ? partial : input, options: [:]).perform(requests)
                if isTile {
                    let request = try #require(requests.first as? VNRecognizeTextRequest)
                    let strings = request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
                    fragments.withLock { $0.append(contentsOf: strings) }
                }
            }
        )
        #expect(analysis.textError == nil)
        #expect(fragments.withLock { $0 }.sorted() == ["1111 1111 now", "Pay 4111 1111", "Pay 4111 1111", "Pay 4111 1121"])
        #expect(analysis.result.textRegions.map(\.text) == rows.map { _ in "Pay \(card) now" })
        let masks = analysis.result.sensitiveRegions.sorted { $0.boundingBox.minY < $1.boundingBox.minY }
        try #require(masks.count == rows.count)
        for (mask, y) in zip(masks, rows) {
            #expect(mask.matchedText == card)
            #expect(mask.boundingBox.contains(CGPoint(x: 337, y: y - 12)))
            #expect(mask.boundingBox.contains(CGPoint(x: 679, y: y - 12)))
            #expect(mask.boundingBox.minX > 310 && mask.boundingBox.maxX < 710)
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

    @Test("Two independent number fields cannot become a card across columns")
    func separateColumns() async throws {
        let fields = [
            Line(text: "4111 1111", x: 160, y: 300, size: 40),
            Line(text: "1111 1111", x: 925, y: 300, size: 40),
        ]
        let image = try screenshot(width: 3000, height: 980, lines: fields)
        let result = try await VisionImageAnalyzer.analyze(
            image: image, options: .init(includeBarcodes: false, includeSensitiveData: true, usesLanguageCorrection: false)
        )
        #expect(result.textRegions.map(\.text) == fields.map(\.text))
        #expect(result.sensitiveRegions.isEmpty)
    }

    @Test("A valid email suffix in either pass cannot expose a continuous prefix from the other",
          arguments: ["harbor@example.org", "harbor@Example.org", "harbor@examp1e.org", "4harbor@Example.org"], [true, false])
    func truncatedEmail(fragment: String, truncatedTile: Bool) async throws {
        let email = "24harbor@example.org"
        let image = try screenshot(width: 3000, height: 980, lines: [
            Line(text: email, x: 240, y: 180, size: 40),
        ])
        let missingDigits = email.count - fragment.count
        let suffix = try screenshot(width: truncatedTile ? 2000 : image.width, height: image.height, lines: [
            Line(text: fragment, x: 240 + missingDigits * 22, y: 180, size: 40),
        ])
        let readings = OSAllocatedUnfairLock(initialState: [SensitiveRegion]())
        let result = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: .init(includeBarcodes: false, includeSensitiveData: true, usesLanguageCorrection: false),
            performRequests: { input, requests in
                let request = try #require(requests.first as? VNRecognizeTextRequest)
                let isTile = input !== image
                let source = !request.usesLanguageCorrection && isTile == truncatedTile ? suffix : input
                try VNImageRequestHandler(cgImage: source, options: [:]).perform(requests)
                if !request.usesLanguageCorrection {
                    let matches = SensitiveDataDetector.detectRegions(
                        from: request.results ?? [], imageSize: CGSize(width: source.width, height: source.height)
                    )
                    readings.withLock { $0.append(contentsOf: matches) }
                }
            }
        )
        #expect(result.textError == nil)
        let observed = readings.withLock { $0 }
        #expect(observed.map(\.matchedText) == (truncatedTile ? [email, fragment] : [fragment, email]))
        #expect(result.result.textRegions.map(\.text) == [email])
        #expect(result.result.sensitiveRegions.map(\.matchedText) == [email])
        let mask = try #require(result.result.sensitiveRegions.first?.boundingBox)
        #expect(mask.contains(CGPoint(x: 245, y: 169)))
        #expect(observed.allSatisfy { mask.contains($0.boundingBox) })
    }

    @Test("One tile match cannot replace both addresses on parallel slanted lines", arguments: [true, false])
    func parallelAddresses(bothInFirstPass: Bool) async throws {
        let address = "harbor@example.org"
        let heading = "All trains leave the central platform and stop at every station along the coast"
        let lines = [
            Line(text: "\(address)  \(heading)", x: 70, y: 720, size: 36, degrees: 15),
            Line(text: address, x: 70, y: 765, size: 36, degrees: 15),
        ]
        let image = try screenshot(width: 3456, height: 1750, lines: lines)
        let firstPass = bothInFirstPass ? image : try screenshot(width: image.width, height: image.height, lines: [lines[0]])
        let analysis = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: .init(includeBarcodes: false, includeSensitiveData: true, usesLanguageCorrection: false),
            performRequests: { input, requests in
                try VNImageRequestHandler(cgImage: input === image ? firstPass : input, options: [:]).perform(requests)
            }
        )
        #expect(analysis.textError == nil)
        #expect(analysis.result.textRegions.map(\.text) == ["\(address) \(heading)", address])
        let masks = analysis.result.sensitiveRegions.sorted { $0.boundingBox.minY < $1.boundingBox.minY }
        try #require(masks.map(\.matchedText) == [address, address])
        #expect(masks[0].boundingBox.contains(CGPoint(x: 386, y: 615)))
        #expect(masks[1].boundingBox.contains(CGPoint(x: 75, y: 756)))
        #expect(masks[0].boundingBox.maxX < 420)
    }

    @Test("A slanted long line leaves an independent email inside its enclosing rectangle readable")
    func emailBesideSlantedLine() async throws {
        let heading = Line(
            text: "All trains leave the central platform and stop at every station along the coast",
            x: 80, y: 740, size: 48, degrees: 15
        )
        let email = Line(text: "harbor@example.org", x: 130, y: 460, size: 32)
        let image = try screenshot(width: 3456, height: 1750, lines: [heading, email])
        let text = try await TextRecognizer.recognize(image: image)
        #expect(text.map(\.text) == [heading.text, email.text])
        let masks = try await SensitiveDataDetector.detectRegions(in: image)
        #expect(masks.map(\.matchedText) == [email.text])
        #expect(masks.first?.boundingBox.contains(CGPoint(x: 136, y: 450)) == true)

        // The first pass may not see the small address at all.
        let onlyHeading = try screenshot(width: image.width, height: image.height, lines: [heading])
        let second = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: .init(includeBarcodes: false, includeSensitiveData: true, usesLanguageCorrection: false),
            performRequests: { input, requests in
                try VNImageRequestHandler(cgImage: input === image ? onlyHeading : input, options: [:]).perform(requests)
            }
        )
        #expect(second.textError == nil)
        #expect(second.result.textRegions.map(\.text) == [heading.text, email.text])
        #expect(second.result.sensitiveRegions.map(\.matchedText) == [email.text])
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

    private func spacingRead(_ crop: CGImage) throws -> [VNRecognizedTextObservation] {
        let request = VNRecognizeTextRequest()
        request.automaticallyDetectsLanguage = true
        try VNImageRequestHandler(cgImage: crop, options: [:]).perform([request])
        return request.results ?? []
    }

    private func isolatedEmailMasks(in image: CGImage) async throws -> [SensitiveRegion] {
        // Capture the initial masks, then verify each on its original crop for comparison.
        let first = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image,
            options: .init(includeText: false, includeBarcodes: false, includeSensitiveData: true, usesLanguageCorrection: false),
            performRequests: { crop, requests in
                if (requests.first as? VNRecognizeTextRequest)?.usesLanguageCorrection == true { return }
                try VNImageRequestHandler(cgImage: crop, options: [:]).perform(requests)
            }
        )
        try #require(first.textError == nil)
        return try first.result.sensitiveRegions.flatMap {
            try SensitiveDataDetector.verifyEmailBoundaries([$0], in: image, read: spacingRead)
        }
    }

    @Test("A neighboring word joined in a multi-line reading stays outside an individually verified email")
    func trailingWordAfterAddress() async throws {
        let context = try makeBitmapContext(width: 900, height: 2100)
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: 900, height: 2100))
        let address = "harbor@example.org"
        let label = NSMutableAttributedString(string: address + " org", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 25, nil)
        ])
        label.addAttribute(
            NSAttributedString.Key(kCTKernAttributeName as String), value: 5.0,
            range: NSRange(location: address.utf16.count - 1, length: 1)
        )
        let line = CTLineCreateWithAttributedString(label)
        for row in 0..<5 {
            context.textPosition = CGPoint(x: 60, y: 2100 - 60 - row * 42)
            CTLineDraw(line, context)
        }
        let image = try #require(context.makeImage())
        let isolated = try await isolatedEmailMasks(in: image)
        let masks = try await SensitiveDataDetector.detectRegions(in: image)
        try #require(isolated.count == 5)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Equality ignores the sources needed to reconcile a helper retry.
        #expect(try encoder.encode(masks) == encoder.encode(isolated))
        let second = try #require(masks.first { $0.boundingBox.contains(CGPoint(x: 100, y: 94)) })
        #expect(second.matchedText == address)
        let suffixStart = 60 + CTLineGetOffsetForStringIndex(line, address.utf16.count + 1, nil)
        #expect(second.boundingBox.maxX <= suffixStart)
    }

    @Test("A gap inside an address must not expose prefix ink covered by its isolated reading",
          arguments: ["ali.lee@example.org", "24harbor@example.org"])
    func spacedLocalPart(address: String) async throws {
        let numeric = address.hasPrefix("24")
        let context = try makeBitmapContext(width: 900, height: 2100)
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: 900, height: 2100))
        let font = CTFontCreateWithName((numeric ? "Helvetica" : "AndaleMono") as CFString, 25, nil)
        let label = NSMutableAttributedString(string: address, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font
        ])
        label.addAttribute(
            NSAttributedString.Key(kCTKernAttributeName as String), value: numeric ? 16.0 : 3.0,
            range: numeric ? NSRange(location: 1, length: 1) : NSRange(location: 0, length: label.length)
        )
        let line = CTLineCreateWithAttributedString(label)
        for row in 0..<4 {
            context.textPosition = CGPoint(x: 60, y: 2100 - 60 - row * 42)
            CTLineDraw(line, context)
        }
        let image = try #require(context.makeImage())
        let isolated = try await isolatedEmailMasks(in: image)
        let masks = try await SensitiveDataDetector.detectRegions(in: image)
        #expect(masks == isolated)
        let complete = isolated.filter { $0.matchedText == address }
        try #require(!complete.isEmpty)
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        let end = 60 + Int(CTLineGetOffsetForStringIndex(line, numeric ? 2 : 4, nil))
        for region in complete {
            let box = region.boundingBox
            let mask = try #require(masks.first { $0.boundingBox.contains(CGPoint(x: box.midX, y: box.midY)) })
            #expect(mask.boundingBox.contains(box))
            var covered = 0, exposed = 0
            for y in Int(box.minY)..<Int(box.maxY) {
                for x in 60..<end where pixels[y * context.bytesPerRow + x * 4] < 240 {
                    let point = CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(y) + 0.5)
                    guard box.contains(point) else { continue }
                    if mask.boundingBox.contains(point) { covered += 1 } else { exposed += 1 }
                }
            }
            #expect(covered > 0)
            #expect(exposed == 0)
        }
    }

    @Test("Every narrowed email has its own spacing read in source coordinates")
    func adjacentEmailBoundaries() throws {
        let address = "harbor@example.org"
        let lines = (0..<3).map { row in
            Line(text: "Desk \(10 + row)  \(address)  message", x: 60 + row * 20, y: 100 + row * 42, size: 25)
        }
        let image = try screenshot(width: 900, height: 300, lines: lines)
        let original = lines.enumerated().map { row, line in
            SensitiveRegion(
                kind: .email, matchedText: "\(10 + row)\(address)message",
                boundingBox: CGRect(x: line.x + 57, y: line.y - 23, width: 403, height: 36)
            )
        }
        var expectedCrops: [CGSize] = []
        let separate = try original.flatMap { region in
            try SensitiveDataDetector.verifyEmailBoundaries([region], in: image) { crop in
                expectedCrops.append(CGSize(width: crop.width, height: crop.height))
                return try spacingRead(crop)
            }
        }
        var reads: [CGSize] = []
        let together = try SensitiveDataDetector.verifyEmailBoundaries(original, in: image) { crop in
            reads.append(CGSize(width: crop.width, height: crop.height))
            return try spacingRead(crop).reversed()
        }
        #expect(reads == expectedCrops)
        #expect(together == separate)
        for (region, line) in zip(together, lines) {
            #expect(region.matchedText == address)
            #expect(region.boundingBox.contains(CGPoint(x: line.x + 108, y: line.y - 10)))
            #expect(region.boundingBox.contains(CGPoint(x: line.x + 337, y: line.y - 10)))
            #expect(region.boundingBox.minX > CGFloat(line.x + 90))
            #expect(region.boundingBox.maxX < CGFloat(line.x + 355))
        }
        let failed = try SensitiveDataDetector.verifyEmailBoundaries(original, in: image) { _ in [] }
        #expect(failed == original)

        let different = SensitiveRegion(
            kind: .email, matchedText: "11other@example.orgmessage", boundingBox: original[1].boundingBox
        )
        let mismatch = try SensitiveDataDetector.verifyEmailBoundaries(
            [original[0], different, original[2]], in: image, read: spacingRead
        )
        #expect(mismatch == [separate[0], different, separate[2]])
    }

    @Test("Only byte-identical email crops can reuse observations, always in the current row's coordinates")
    func identicalEmailCrops() throws {
        let address = "harbor@example.org"
        let line = Line(text: "Desk 10  \(address)  message", x: 60, y: 64, size: 25)
        let row = try screenshot(width: 900, height: 128, lines: [line])
        let markers: [UInt8] = [255, 255, 254, 255, 253, 252, 251, 250, 249, 248, 247, 246, 255]
        let context = try makeBitmapContext(width: row.width, height: row.height * markers.count)
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        let regions = markers.enumerated().map { index, byte in
            let y = index * row.height
            context.draw(row, in: CGRect(x: 0, y: context.height - y - row.height, width: row.width, height: row.height))
            // Only one channel of a pixel outside the text varies.
            pixels[(y + 64) * context.bytesPerRow + 24 * 4] = byte
            return SensitiveRegion(
                kind: .email, matchedText: "10\(address)message",
                boundingBox: CGRect(x: line.x + 57, y: y + line.y - 23, width: 403, height: 36)
            )
        }
        let image = try #require(context.makeImage())
        var reads = 0
        let verified = try SensitiveDataDetector.verifyEmailBoundaries(regions, in: image) { crop in
            reads += 1
            return try spacingRead(crop)
        }
        // Only the second and fourth crops hit. The last one has aged out.
        #expect(reads == regions.count - 2)
        try #require(verified.count == regions.count)
        let first = verified[0]
        for (index, mask) in verified.enumerated() {
            #expect(mask.matchedText == address)
            #expect(mask.boundingBox == first.boundingBox.offsetBy(dx: 0, dy: CGFloat(index * row.height)))
        }
        var retried = 0
        let retry = try SensitiveDataDetector.verifyEmailBoundaries(Array(regions.prefix(4)), in: image) { crop in
            retried += 1
            return retried == 2 ? try spacingRead(crop) : []
        }
        #expect(retried == 3)
        #expect(retry == [regions[0], verified[1], regions[2], verified[3]])

        let other = SensitiveRegion(kind: .email, matchedText: "other@example.org", boundingBox: regions[1].boundingBox)
        let mismatch = try SensitiveDataDetector.verifyEmailBoundaries(
            [regions[0], other], in: image, read: spacingRead
        )
        #expect(mismatch == [verified[0], other])

        // A separate mask can differ by less than one 8-bit alpha step.
        let alpha = try #require(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 16, bytesPerRow: image.width * 2,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
        ))
        alpha.setFillColor(.white)
        alpha.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let coverage = try #require(alpha.data).assumingMemoryBound(to: UInt16.self)
        coverage[(row.height + 64) * image.width + 24] = UInt16.max - 1
        let mask = try #require(alpha.makeImage())
        let masked = try #require(image.masking(mask))
        var maskedReads = 0
        let separate = try SensitiveDataDetector.verifyEmailBoundaries(Array(regions.prefix(2)), in: masked) { crop in
            maskedReads += 1
            return try spacingRead(crop)
        }
        #expect(maskedReads == 2)
        #expect(separate == Array(verified.prefix(2)))

        let cancellation = VisionRequestCancellationState()
        var started = 0
        #expect(throws: CancellationError.self) {
            try SensitiveDataDetector.verifyEmailBoundaries(
                Array(regions.prefix(2)), in: image, cancellation: cancellation
            ) { crop in
                started += 1
                cancellation.cancel()
                return try spacingRead(crop)
            }
        }
        #expect(started == 1)
    }

    @Test("Email checks use the original crop even when lines look alike or observations are missing", arguments: [15, 30])
    func emailSpacingLimits(gap: Int) throws {
        let context = try makeBitmapContext(width: 420, height: 800)
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: 420, height: 800))
        context.setFillColor(.black)
        let original = (0..<17).map { row in
            let y = 40 + row * 42
            // Distinguish each crop by a single pixel outside the address.
            context.fill(CGRect(x: 10 + row, y: 800 - y - 20, width: 1, height: 1))
            context.fill(CGRect(x: 74, y: 800 - y - 28, width: 46, height: 20))
            context.fill(CGRect(x: 120 + gap, y: 800 - y - 28, width: 180, height: 20))
            return SensitiveRegion(
                kind: .email, matchedText: "harbor@example.org",
                boundingBox: CGRect(x: 65, y: y, width: 280, height: 36)
            )
        }
        let image = try #require(context.makeImage())
        let single = try spacingRead(screenshot(width: 420, height: 108, lines: [
            Line(text: "harbor@example.org", x: 74, y: 64, size: 25)
        ]))
        try #require(single.count == 1)
        func check(_ regions: [SensitiveRegion], reading: (Int) -> [VNRecognizedTextObservation]) throws {
            var sizes: [CGSize] = []
            let verified = try SensitiveDataDetector.verifyEmailBoundaries(regions, in: image) { crop in
                sizes.append(CGSize(width: crop.width, height: crop.height))
                return reading(sizes.count)
            }
            #expect(verified == regions)
            #expect(sizes == Array(repeating: CGSize(width: 420, height: 108), count: regions.count))
        }
        try check(original) { _ in single }
        try check(original) { _ in [] }
        // Equal totals can hide a duplicated observation and a missing one.
        try check(original) { row in row == 2 ? single + single : row == 3 ? [] : single }
        var different = original
        different[3] = SensitiveRegion(kind: .email, matchedText: "other@example.org", boundingBox: original[3].boundingBox)
        try check(different) { _ in single }
        var reads = 0
        #expect(throws: CancellationError.self) {
            try SensitiveDataDetector.verifyEmailBoundaries(original, in: image) { _ in
                reads += 1
                throw CancellationError()
            }
        }
        #expect(reads == 1)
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

    @Test("Email padding stops at neighboring ink only with both empty columns and confirmed spaces")
    func emailPadding() async throws {
        let context = try makeBitmapContext(width: 800, height: 268)
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: 800, height: 268))
        context.setFillColor(.black)
        // Each adjacent word intrudes two pixels into the four-pixel safety margin.
        for ink in [180..<202, 245..<555, 598..<620] {
            context.fill(CGRect(x: ink.lowerBound, y: 124, width: ink.count, height: 20))
        }
        let address = "harbor@example.org"
        let region = SensitiveRegion(
            kind: .email, matchedText: address, boundingBox: CGRect(x: 200, y: 110, width: 400, height: 48)
        )
        let image = try #require(context.makeImage())
        for spaced in [true, false] {
            let text = spaced ? "Pay \(address) today" : address
            let result = try SensitiveDataDetector.verifyEmailBoundaries([region], in: image) { crop in
                let correction = try screenshot(width: crop.width, height: crop.height, lines: [
                    Line(text: text, x: spaced ? 95 : 167, y: 84, size: 36),
                ])
                let request = VNRecognizeTextRequest()
                try VNImageRequestHandler(cgImage: correction, options: [:]).perform([request])
                let observations = try #require(request.results)
                #expect(observations.first?.topCandidates(1).first?.string == text)
                return observations
            }
            let expected = spaced ? region.boundingBox.insetBy(dx: 2, dy: 0) : region.boundingBox
            #expect(result.map(\.boundingBox) == [expected])
            let partial = VisionImagePartialAnalysisResult(
                result: .init(textRegions: [], barcodeRegions: [], sensitiveRegions: [region]),
                textError: NSError(domain: "TileFailure", code: 1)
            )
            let recovered = try await SensitiveDataDetector.resolveRegions(from: partial) { _ in
                try JSONDecoder().decode([SensitiveRegion].self, from: JSONEncoder().encode(result))
            }
            #expect(recovered.map(\.boundingBox) == [expected])
        }

        context.fill(CGRect(x: 200, y: 134, width: 400, height: 1))
        let interrupted = try #require(context.makeImage())
        let unchanged = try SensitiveDataDetector.verifyEmailBoundaries([region], in: interrupted) { _ in
            Issue.record("A line crossing both gaps must rule out trimming")
            return []
        }
        #expect(unchanged == [region])
    }

    @Test("Both edges in one blank gap cannot shrink an email to an invalid rectangle")
    func collapsedEmailCorrection() throws {
        let image = try screenshot(width: 920, height: 250, lines: [
            Line(text: "Pay", x: 60, y: 145), Line(text: "today", x: 765, y: 145),
        ])
        let region = SensitiveRegion(
            kind: .email, matchedText: "Payharbor@example.orgtoday",
            boundingBox: CGRect(x: 45, y: 115, width: 810, height: 40)
        )
        var checked = false
        let result = try SensitiveDataDetector.verifyEmailBoundaries([region], in: image) { crop in
            let correction = try screenshot(width: crop.width, height: crop.height, lines: [
                Line(text: "Pay harbor@example.org today", x: 275, y: 70),
            ])
            let request = VNRecognizeTextRequest()
            try VNImageRequestHandler(cgImage: correction, options: [:]).perform([request])
            let observations = try #require(request.results)
            #expect(observations.first?.topCandidates(1).first?.string == "Pay harbor@example.org today")
            checked = true
            return observations
        }
        #expect(checked)
        #expect(result == [region])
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

    private func gridContext(vertical: Bool, horizontal: Bool) throws -> CGContext {
        let context = try makeBitmapContext(width: 2600, height: 480)
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: 2600, height: 480))
        context.setFillColor(CGColor(gray: 0.96, alpha: 1))
        if vertical {
            for x in stride(from: 0, to: 2600, by: 100) {
                context.fill(CGRect(x: x, y: 0, width: 1, height: 480))
            }
        }
        if horizontal {
            for y in stride(from: 0, to: 480, by: 80) {
                context.fill(CGRect(x: 0, y: y, width: 2600, height: 1))
            }
        }
        return context
    }

    @Test("Plain grid tiles skip OCR while even a single faint pixel keeps a tile eligible",
          arguments: [(true, false), (false, true), (true, true)])
    func faintGridTiles(vertical: Bool, horizontal: Bool) async throws {
        let context = try gridContext(vertical: vertical, horizontal: horizontal)
        for hasInk in [false, true] {
            if hasInk {
                context.setFillColor(CGColor(gray: 0.99, alpha: 1))
                context.fill(CGRect(x: 1633, y: 217, width: 1, height: 1))
            }
            let image = try #require(context.makeImage())
            let calls = OSAllocatedUnfairLock(initialState: [Int]())
            _ = try await VisionImageAnalyzer.analyzeBestEffort(
                image: image, options: .default,
                performRequests: { input, batch in
                    #expect(batch.contains { $0 is VNDetectBarcodesRequest } == (input === image))
                    calls.withLock { $0.append(input.width) }
                }
            )
            #expect(calls.withLock { $0 } == (hasInk ? [2600, 1200] : [2600]))
        }
    }

    @Test("A grid keeps pale small type in a detail tile and the QR payload in source coordinates")
    func faintTextAndCode() async throws {
        let context = try gridContext(vertical: true, horizontal: false)
        let label = NSAttributedString(string: "Review sample order 21 today", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 14, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.65, alpha: 1)
        ])
        context.textPosition = CGPoint(x: 1505, y: 360)
        CTLineDraw(CTLineCreateWithAttributedString(label), context)

        let payload = "https://example.org/small"
        let generator = CIFilter.qrCodeGenerator()
        generator.message = Data(payload.utf8)
        let output = try #require(generator.outputImage)
        let code = try #require(CIContext().createCGImage(output, from: output.extent))
        let rect = CGRect(x: 2350, y: 120, width: code.width * 6, height: code.height * 6)
        context.interpolationQuality = .none
        context.draw(code, in: rect)
        let image = try #require(context.makeImage())
        let analysis = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image, options: .init(languages: ["en-US"]),
            performRequests: { input, requests in
                // Simulate a whole-image text miss so only the tile can recover this row.
                let batch = input === image ? requests.filter { $0 is VNDetectBarcodesRequest } : requests
                try VNImageRequestHandler(cgImage: input, options: [:]).perform(batch)
            }
        )
        #expect(analysis.textError == nil && analysis.barcodeError == nil)
        #expect(analysis.result.textRegions.contains {
            $0.text.contains("Review sample order 21") && $0.boundingBox.contains(CGPoint(x: 1545, y: 115))
        })
        let qr = try #require(analysis.result.barcodeRegions.first)
        #expect(qr.text == payload && qr.isQRCode)
        #expect(qr.boundingBox.contains(CGPoint(x: rect.midX, y: 480 - rect.midY)))
    }

    @Test("A failed tile preserves each earlier match even when the whole image found none", arguments: 1...4)
    func interruptedTiles(failingTile: Int) async throws {
        let lines = (0..<4).map { Line(text: "harbor@example.org", x: 100, y: 180 + 1100 * $0, size: 36) }
        let image = try screenshot(width: 1000, height: 4500, lines: lines)
        let partial = try await failTile(failingTile, in: image)
        let masks = partial.result.sensitiveRegions
        #expect(masks.count == failingTile - 1)
        for line in lines.prefix(failingTile - 1) {
            let ink = CGPoint(x: line.x + 20, y: line.y - 12)
            #expect(masks.contains { $0.matchedText == line.text && $0.boundingBox.contains(ink) })
        }
    }

    @Test("A complete email deferred at the right edge survives a failed reread")
    func deferredTileMatch() async throws {
        let image = try screenshot(width: 2100, height: 520, lines: [
            Line(text: "harbor@example.org", x: 853, y: 160, size: 36),
            Line(text: "Last", x: 1700, y: 260)
        ])
        // The deferred line moves the next tile left. Without it only 1000 px would remain.
        let partial = try await failTile(2, in: image, expectedWidth: 1200)
        let match = try #require(partial.result.sensitiveRegions.first)
        #expect(match.matchedText == "harbor@example.org")
        #expect(match.boundingBox.contains(CGPoint(x: 865, y: 145)))
        #expect(match.boundingBox.maxX > 1180)
    }

    @Test("An empty reread keeps the edge field out of ordinary OCR but in the mask",
          arguments: [true, false], [true, false])
    func emptyEdgeReread(right: Bool, fast: Bool) async throws {
        let address = "harbor@example.org"
        let image = try screenshot(width: right ? 2100 : 600, height: right ? 520 : 2100, lines: [
            Line(text: address, x: right ? 853 : 100, y: right ? 160 : 1188, size: 36),
            Line(text: "Last", x: right ? 1700 : 130, y: right ? 260 : 1650)
        ])
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let result = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image, options: .init(
                includeBarcodes: false, includeSensitiveData: true, languages: ["en-US"], usesLanguageCorrection: false
            ),
            allowsFastFallback: { true },
            performRequests: { input, requests in
                guard input !== image else { return }
                let index = reads.withLock {
                    $0 += 1
                    return $0
                }
                if index == 1 {
                    try VNImageRequestHandler(cgImage: input, options: [:]).perform(requests)
                } else if fast && index == 2 {
                    throw NSError(domain: "TextRecognition.CRImageReaderError", code: 1)
                }
            }
        )
        #expect(reads.withLock { $0 } == (fast ? 3 : 2))
        #expect(result.textError == nil)
        #expect(result.result.textRegions.isEmpty)
        #expect(result.result.sensitiveRegions.map(\.matchedText) == [address])
    }

    @Test("A later tile failure cannot restore an edge field already replaced by an accurate reread")
    func completedEdgeReread() async throws {
        let image = try screenshot(width: 3300, height: 520, lines: [
            Line(text: "harbor@example.org", x: 853, y: 160, size: 36), Line(text: "Last", x: 2900, y: 260)
        ])
        let partial = try await failTile(3, in: image)
        let healthy = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image, options: .init(
                includeBarcodes: false, includeSensitiveData: true, languages: ["en-US"], usesLanguageCorrection: false
            ),
            performRequests: { input, requests in
                if input !== image { try VNImageRequestHandler(cgImage: input, options: [:]).perform(requests) }
            }
        )
        #expect(healthy.result.textRegions.map(\.text) == ["harbor@example.org", "Last"])
        #expect(healthy.result.sensitiveRegions.map(\.matchedText) == ["harbor@example.org"])
        #expect(partial.result.sensitiveRegions == healthy.result.sensitiveRegions)
        let recovered = try await SensitiveDataDetector.resolveRegions(from: partial) { _ in
            healthy.result.sensitiveRegions
        }
        #expect(recovered == healthy.result.sensitiveRegions)
    }

    @Test("A smaller fast field cannot narrow the accurate first pass", arguments: [false, true])
    func fastTileCoverage(projected: Bool) async throws {
        let address = "harbor@example.org"
        let image = try screenshot(width: 3300, height: 520, lines: [
            Line(text: address, x: 100, y: 150, size: 36), Line(text: "Last", x: 2650, y: 290, size: 48)
        ])
        let smaller = try screenshot(width: 2000, height: 520, lines: [
            Line(text: address, x: 135, y: 150, size: 28.8)
        ])
        let reads = OSAllocatedUnfairLock(initialState: [SensitiveRegion]())
        let result = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image, options: .init(
                includeBarcodes: false, includeSensitiveData: true, languages: ["en-US"], usesLanguageCorrection: false
            ),
            allowsFastFallback: { true },
            performRequests: { input, requests in
                let request = try #require(requests.first as? VNRecognizeTextRequest)
                if input.width == smaller.width, request.recognitionLevel == .accurate {
                    throw NSError(domain: "TextRecognition.CRImageReaderError", code: 1)
                }
                let source = projected && request.recognitionLevel == .fast ? smaller : input
                try VNImageRequestHandler(cgImage: source, options: [:]).perform(requests)
                if input === image || request.recognitionLevel == .fast {
                    let fields = SensitiveDataDetector.detectRegions(
                        from: request.results ?? [], imageSize: CGSize(width: input.width, height: input.height)
                    )
                    reads.withLock { $0.append(contentsOf: fields) }
                }
            }
        )
        let observed = reads.withLock { $0 }
        try #require(observed.map(\.matchedText) == [address, address])
        if projected { #expect(!observed[1].boundingBox.contains(observed[0].boundingBox)) }
        #expect(result.textError == nil)
        #expect(result.result.sensitiveRegions.map(\.matchedText) == [address])
        let mask = try #require(result.result.sensitiveRegions.first?.boundingBox)
        #expect(observed.allSatisfy { mask.contains($0.boundingBox) })
    }

    @Test("A deferred field is independent of other fields on its line", arguments: [false, true])
    func partialEdgeReread(interrupted: Bool) async throws {
        // Hold the line geometry constant and vary just the field-level evidence.
        let row = CGRect(x: 0, y: 0, width: 900, height: 60)
        let observation = VNRecognizedTextObservation(boundingBox: CGRect(x: 0, y: 0, width: 1, height: 1))
        func field(_ x: Int, inset: CGFloat = 0, level: RecognitionLevel = .accurate, exact: Bool = true)
            -> SensitiveDataDetector.ObservedMatch {
            let box = CGRect(x: x, y: 0, width: 260, height: 60).insetBy(dx: inset, dy: inset)
            return .init(
                region: SensitiveRegion(kind: .email, matchedText: "harbor@example.org", boundingBox: box),
                line: RecognizedLine(observation: observation, tile: row, level: level), hasExactBox: exact
            )
        }
        let left = field(20), right = field(320), added = field(620, level: .fast)
        let fine = field(20, inset: 10), fast = field(20, inset: 10, level: .fast)
        let estimate = field(20, inset: 10, exact: false)
        for (reads, expected) in [([], left), ([fine], fine), ([fast], left), ([estimate], left), ([fine, fine], left)] {
            let regions = SensitiveDataDetector.reconcile(
                [], deferred: [left, right], with: reads + [added], interrupted: interrupted, recordRefinements: true
            )
            let partial = VisionImagePartialAnalysisResult(
                result: .init(textRegions: [], barcodeRegions: [], sensitiveRegions: regions),
                textError: interrupted ? NSError(domain: "TileFailure", code: 3) : nil
            )
            let result = try await SensitiveDataDetector.resolveRegions(from: partial) { throw $0 }
            #expect(result.sorted { $0.boundingBox.minX < $1.boundingBox.minX } == [expected, right, added].map(\.region))
        }
    }

    @Test("Only an unambiguous exact tile refines the same whole-image occurrence on retry")
    func recoveredPrecision() async throws {
        let image = try screenshot(width: 600, height: 180, lines: [
            Line(text: "harbor@example.org", x: 100, y: 105, size: 36)
        ])
        let request = VNRecognizeTextRequest()
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let observation = try #require(request.results?.first)
        // Project a single observation onto whole, edge and reread grids with the same midpoint.
        let coarse = RecognizedLine(observation: observation, tile: CGRect(x: 0, y: 0, width: 600, height: 360))
        let edge = RecognizedLine(
            observation: observation, tile: CGRect(x: 0, y: coarse.box.midY / 4, width: 600, height: 270)
        )
        let fine = RecognizedLine(
            observation: observation, tile: CGRect(x: 0, y: coarse.box.midY / 2, width: 600, height: 180)
        )
        let size = CGSize(width: 600, height: 720)
        let first = try #require(SensitiveDataDetector.detectRegions(from: [coarse], imageSize: size).first)
        let deferred = try #require(SensitiveDataDetector.detectRegions(from: [edge], imageSize: size).first)
        let precise = try #require(SensitiveDataDetector.detectRegions(from: [fine], imageSize: size).first)
        let elsewhere = SensitiveRegion(
            kind: first.kind, matchedText: first.matchedText, boundingBox: first.boundingBox.offsetBy(dx: 0, dy: 360)
        )
        try #require(first.boundingBox.contains(deferred.boundingBox) && first != deferred)
        try #require(deferred.boundingBox.contains(precise.boundingBox) && deferred != precise)
        let partial = VisionImagePartialAnalysisResult(
            result: .init(textRegions: [], barcodeRegions: [], sensitiveRegions: [first, deferred, elsewhere]),
            textError: NSError(domain: "TileFailure", code: 2)
        )
        let fast = RecognizedLine(observation: observation, tile: fine.tile, level: .fast)
        let other = RecognizedLine(observation: observation, tile: coarse.tile.offsetBy(dx: 0, dy: 360), level: .fast)
        for (tiles, record, direct, recovered) in [
            ([fine], true, [precise], precise), ([fine], false, [precise], first),
            ([fast], true, [first], first), ([fine, fine], true, [first], first),
            ([fine, other], true, [precise, elsewhere], precise)
        ] {
            let retry = SensitiveDataDetector.detectRegions(
                from: [coarse], tiles: .init(lines: tiles, deferred: [edge], error: nil),
                imageSize: size, recordRefinements: record
            )
            #expect(retry == direct)
            let result = try await SensitiveDataDetector.resolveRegions(from: partial) { _ in
                try JSONDecoder().decode([SensitiveRegion].self, from: JSONEncoder().encode(retry))
            }
            #expect(result.sorted { $0.boundingBox.minY < $1.boundingBox.minY } == [recovered, elsewhere])
        }
    }

    private func failTile(
        _ index: Int, in image: CGImage, expectedWidth: Int? = nil
    ) async throws -> VisionImagePartialAnalysisResult {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let error = NSError(domain: "TileFailure", code: index)
        let result = try await VisionImageAnalyzer.analyzeBestEffort(
            image: image, options: .init(
                includeText: false, includeBarcodes: false, includeSensitiveData: true,
                languages: ["en-US"], usesLanguageCorrection: false
            ),
            allowsFastFallback: { false },
            performRequests: { input, requests in
                guard input !== image else { return }
                let tile = reads.withLock {
                    $0 += 1
                    return $0
                }
                if tile == index {
                    if let expectedWidth { #expect(input.width == expectedWidth) }
                    throw error
                }
                try VNImageRequestHandler(cgImage: input, options: [:]).perform(requests)
            }
        )
        #expect((result.textError as NSError?) == error)
        #expect(reads.withLock { $0 } == index)
        return result
    }

    @Test("Cancelling in a tile discards earlier matches and returns the only permit", arguments: [1, 2])
    func cancelInTile(tile: Int) async throws {
        let image = try screenshot(width: 3300, height: 800, lines: [
            Line(text: "harbor@example.org", x: 40, y: 100, size: 36),
            Line(text: "Middle", x: 1450, y: 120), Line(text: "Last", x: 3100, y: 120)
        ])
        let limiter = VisionConcurrencyLimiter(maxConcurrent: 1)
        let inTile = AsyncSignal()
        let resumeRead = DispatchSemaphore(value: 0)
        defer { resumeRead.signal() }
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let task = Task {
            try await VisionImageAnalyzer.analyzeBestEffort(
                image: image, options: .init(includeBarcodes: false, includeSensitiveData: true), limiter: limiter,
                performRequests: { input, requests in
                    let count = calls.withLock {
                        $0 += 1
                        return $0
                    }
                    if count == tile + 1 {
                        inTile.signal()
                        _ = resumeRead.wait(timeout: .now() + 5)
                        if tile > 1 { throw NSError(domain: "LateFailure", code: 1) }
                    } else if input !== image {
                        try VNImageRequestHandler(cgImage: input, options: [:]).perform(requests)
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
        #expect(calls.withLock { $0 } == tile + 1)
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
        let result = TextRecognizer.rejoinFragments(regions, within: originals.map { CGPath(rect: $0, transform: nil) })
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
