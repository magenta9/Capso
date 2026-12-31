import CoreGraphics
import CoreText
import Vision
import XCTest
@testable import OCRKit

final class TiledRedactionTests: XCTestCase {
    private func canvas(width: Int, height: Int) throws -> CGContext {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context
    }

    @discardableResult
    private func draw(
        _ text: String, in context: CGContext, x: CGFloat, y: CGFloat, size: CGFloat, degrees: CGFloat = 0
    ) -> CTLine {
        let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
        ))
        context.saveGState()
        context.translateBy(x: x, y: CGFloat(context.height) - y)
        context.rotate(by: degrees * .pi / 180)
        context.textPosition = .zero
        CTLineDraw(line, context)
        context.restoreGState()
        return line
    }

    func testFailureInSecondTileKeepsBothWholeImageLinesWithoutDuplicatingTheFirstTile() throws {
        let context = try canvas(width: 1000, height: 3450)
        let addresses = ["harbor@example.org", "lighthouse@example.org"]
        draw(addresses[0], in: context, x: 90, y: 200, size: 46)
        draw(addresses[1], in: context, x: 90, y: 2500, size: 46)
        let image = try XCTUnwrap(context.makeImage())
        var interrupted = false
        let reading = try TiledTextRequest.perform(on: image) { input, tile in
            if tile.minY > 0 {
                interrupted = true
                throw URLError(.cannotDecodeContentData)
            }
            return try TiledTextRequest.read(input, tile: tile) { $0.recognitionLanguages = ["en-US"] }
        }
        XCTAssertTrue(interrupted)
        let lines = try reading.textLines(requireComplete: false)
        XCTAssertEqual(lines.compactMap { $0.observation.topCandidates(1).first?.string }.sorted(), addresses)
        XCTAssertThrowsError(try reading.textLines(requireComplete: true)) {
            XCTAssertEqual(($0 as? URLError)?.code, .cannotDecodeContentData)
        }
    }

    func testTileFailureWithoutUsableTextAndVisionCancellationPropagate() throws {
        let context = try canvas(width: 1000, height: 3450)
        draw("harbor@example.org", in: context, x: 90, y: 200, size: 46)
        let image = try XCTUnwrap(context.makeImage())
        for cancelled in [false, true] {
            XCTAssertThrowsError(try TiledTextRequest.perform(on: image) { input, tile in
                if input.height == image.height {
                    guard cancelled else { return [] }
                    return try TiledTextRequest.read(input, tile: tile) { $0.recognitionLanguages = ["en-US"] }
                }
                if cancelled { throw NSError(domain: VNErrorDomain, code: VNErrorCode.requestCancelled.rawValue) }
                throw URLError(.cannotDecodeContentData)
            }) { error in
                if cancelled {
                    XCTAssertTrue(error is CancellationError)
                } else {
                    XCTAssertEqual((error as? URLError)?.code, .cannotDecodeContentData)
                }
            }
        }
    }

    func testIncompleteScanKeepsAnAddressFoundOnlyInAnEarlierTile() throws {
        let context = try canvas(width: 1000, height: 3450)
        draw("harbor@example.org", in: context, x: 90, y: 200, size: 46)
        draw("unread row", in: context, x: 90, y: 1600, size: 46)
        let image = try XCTUnwrap(context.makeImage())
        let reading = try TiledTextRequest.perform(on: image) { input, tile in
            if input.height == image.height { return [] }
            if tile.minY > 0 { throw URLError(.cannotDecodeContentData) }
            return try TiledTextRequest.read(input, tile: tile) { $0.recognitionLanguages = ["en-US"] }
        }
        let scan = SensitiveDataDetector.scan(reading, in: image, languages: ["en-US"], level: .accurate)
        XCTAssertFalse(scan.isComplete)
        XCTAssertEqual(scan.regions.map(\.matchedText), ["harbor@example.org"])
        XCTAssertTrue(try XCTUnwrap(scan.regions.first).boundingBox.contains(CGPoint(x: 100, y: 190)))
    }

    func testFailedTileCannotHideAWholeImageLineInsideASlantedHeading() throws {
        let context = try canvas(width: 3456, height: 1750)
        let address = "harbor@example.org"
        draw("All trains leave the central platform and stop at every station along the coast",
             in: context, x: 80, y: 740, size: 48, degrees: 15)
        draw(address, in: context, x: 130, y: 460, size: 32)
        let image = try XCTUnwrap(context.makeImage())
        let reading = try TiledTextRequest.perform(on: image) { input, tile in
            guard input.width == image.width else { throw URLError(.cannotDecodeContentData) }
            return try TiledTextRequest.read(input, tile: tile) { $0.recognitionLanguages = ["en-US"] }
        }
        XCTAssertTrue(reading.lines.contains { $0.observation.topCandidates(1).first?.string == address })
    }

    func testSlantedHeadingLeavesAnUnrelatedAddressReadableInsideItsBounds() async throws {
        let context = try canvas(width: 3456, height: 1750)
        let address = "harbor@example.org"
        draw("All trains leave the central platform and stop at every station along the coast",
             in: context, x: 80, y: 740, size: 48, degrees: 15)
        draw(address, in: context, x: 130, y: 460, size: 32)
        let image = try XCTUnwrap(context.makeImage())
        let lines = try await TextRecognizer.recognize(image: image)
        XCTAssertTrue(lines.contains { $0.text == address })
        let regions = try await SensitiveDataDetector.detectRegions(in: image)
        XCTAssertEqual(regions.map(\.matchedText), [address])
        XCTAssertTrue(try XCTUnwrap(regions.first).boundingBox.contains(CGPoint(x: 136, y: 450)))
    }

    func testAWholeImageMisreadCannotEraseAStaggeredColumnOfAddresses() async throws {
        let context = try canvas(width: 3100, height: 1880)
        let addresses = (0..<18).map { "\(31 + $0)harbor@example.org" }
        for (row, address) in addresses.enumerated() {
            draw(address, in: context, x: CGFloat(680 + row * 75), y: CGFloat(80 + row * 93), size: 22)
        }
        let image = try XCTUnwrap(context.makeImage())
        let regions = try await SensitiveDataDetector.detectRegions(in: image)
            .sorted { $0.boundingBox.minY < $1.boundingBox.minY }
        XCTAssertEqual(regions.map(\.matchedText), addresses)
        for (row, region) in regions.enumerated() {
            XCTAssertTrue(region.boundingBox.contains(CGPoint(x: 684 + row * 75, y: 71 + row * 93)))
        }
    }

    func testRereadingTilesCannotLoseAnAddressAtTheEndOfAnEdgeAlignedLine() async throws {
        let address = "harbor@example.org"
        let text = "All trains leave the central platform and stop at every station along the coast \(address) now"
        for size: CGFloat in [50, 56] {
            let context = try canvas(width: 3320, height: 550)
            let line = draw(text, in: context, x: 5, y: size - 3, size: size)
            let image = try XCTUnwrap(context.makeImage())
            let lines = try await TextRecognizer.recognize(image: image, usesLanguageCorrection: false)
            XCTAssertTrue(lines.contains { $0.text.contains(address) })
            let regions = try await SensitiveDataDetector.detectRegions(in: image)
            XCTAssertEqual(regions.map(\.matchedText), [address])
            let range = (text as NSString).range(of: address)
            for index in [range.location, NSMaxRange(range) - 1] {
                let x = 5 + CTLineGetOffsetForStringIndex(line, index, nil)
                let point = CGPoint(x: x + 4, y: size - 12)
                XCTAssertTrue(regions.contains { $0.boundingBox.contains(point) })
            }
        }
    }

    func testEmailMaskPreservesItsEdgesWithoutSwallowingNeighborsAcrossTiles() async throws {
        let context = try canvas(width: 3840, height: 2160)
        let address = "harbor@example.org"
        let expected = (0..<5).map { row -> CGRect in
            let text = "Desk \(21 + row)  \(address)  message"
            let y = CGFloat(1350 + row * 125)
            let line = draw(text, in: context, x: 2070, y: y, size: 26)
            let range = (text as NSString).range(of: address)
            let left = CTLineGetOffsetForStringIndex(line, range.location, nil)
            let right = CTLineGetOffsetForStringIndex(line, NSMaxRange(range), nil)
            return CGRect(x: 2070 + left, y: y - 12, width: right - left, height: 8)
        }
        let image = try XCTUnwrap(context.makeImage())
        let regions = try await SensitiveDataDetector.detectRegions(in: image)
            .sorted { $0.boundingBox.minY < $1.boundingBox.minY }
        XCTAssertEqual(regions.count, expected.count)
        for (region, ink) in zip(regions, expected) {
            XCTAssertEqual(region.matchedText, address)
            XCTAssertTrue(region.boundingBox.contains(ink.insetBy(dx: 2, dy: 0)))
            XCTAssertGreaterThan(region.boundingBox.minX, ink.minX - 16)
            XCTAssertLessThan(region.boundingBox.maxX, ink.maxX + 16)
        }
    }

    func testWidelySpacedNumericLocalPartStaysCoveredOnEveryRow() async throws {
        let context = try canvas(width: 900, height: 2100)
        let address = "24harbor@example.org"
        let label = NSMutableAttributedString(string: address, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 25, nil)
        ])
        label.addAttribute(NSAttributedString.Key(kCTKernAttributeName as String), value: 16.0,
                           range: NSRange(location: 1, length: 1))
        let line = CTLineCreateWithAttributedString(label)
        for row in 0..<4 {
            context.textPosition = CGPoint(x: 60, y: 2100 - 60 - row * 42)
            CTLineDraw(line, context)
        }

        let image = try XCTUnwrap(context.makeImage())
        let regions = try await SensitiveDataDetector.detectRegions(in: image)
            .sorted { $0.boundingBox.minY < $1.boundingBox.minY }
        XCTAssertEqual(regions.count, 4)
        for (row, region) in regions.enumerated() {
            XCTAssertEqual(region.matchedText, address)
            XCTAssertTrue(region.boundingBox.contains(CGPoint(x: 63, y: 51 + row * 42)))
        }
    }
}
