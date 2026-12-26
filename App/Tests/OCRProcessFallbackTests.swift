import CoreGraphics
import CoreText
import OCRKit
import XCTest
@testable import Capso

final class OCRProcessFallbackTests: XCTestCase {
    private static let engineError = NSError(
        domain: "TextRecognition.CRImageReaderError", code: 1
    )

    func testPreparationCommandsRunWithoutStartingTheApplication() async throws {
        XCTAssertFalse(OCRProcessFallback.runHelperIfRequested())
        try await OCRProcessFallback.prewarmInFreshProcess(.primary)
        try await OCRProcessFallback.prewarmInFreshProcess(.otherScripts)
    }

    func testFreshProcessUsesItsFirstReadOnlyForATileEngineFailure() throws {
        let line = TextRegion(text: "渡口", boundingBox: CGRect(x: 72, y: 310, width: 120, height: 60), confidence: 1)
        let partial = VisionImagePartialAnalysisResult(
            result: .empty, textError: Self.engineError, textBeforeTileFailure: [line]
        )
        let recovered = try OCRFallbackRouter.textInFreshProcess(partial)
        XCTAssertEqual(recovered.map(\.text), [line.text])
        XCTAssertEqual(recovered.map(\.boundingBox), [line.boundingBox])

        let unrelated = NSError(domain: "OtherOCRFailure", code: 42)
        XCTAssertThrowsError(try OCRFallbackRouter.textInFreshProcess(.init(
            result: .empty, textError: unrelated, textBeforeTileFailure: [line]
        ))) { XCTAssertEqual($0 as NSError, unrelated) }
        XCTAssertThrowsError(try OCRFallbackRouter.textInFreshProcess(.init(
            result: .empty, textError: Self.engineError
        ))) { XCTAssertEqual($0 as NSError, Self.engineError) }
    }

    func testMalformedHelperCommandDoesNotFallThroughToNormalLaunch() async throws {
        let executable = try XCTUnwrap(Bundle.main.executableURL)
        for arguments in [
            ["--capso-ocr-prewarm", "extra"], ["--capso-ocr-helper"],
            ["--capso-ocr-helper", "file:///input", "file:///output", "fast", "sensitive"]
        ] {
            let status = try await OCRProcessFallback.runProcess(executableURL: executable, arguments: arguments)
            XCTAssertEqual(status, EX_USAGE)
        }
    }

    func testLatchedRetryReturnsExactSensitiveRegionsFromTheHelper() async throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 1000, height: 140, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 1000, height: 140))
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: "Contact jane.doe@example.com for details",
            attributes: [.init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica" as CFString, 42, nil)]
        ))
        context.textPosition = CGPoint(x: 40, y: 48)
        CTLineDraw(line, context)
        let image = try XCTUnwrap(context.makeImage())
        let expected = try await SensitiveDataDetector.detectRegions(in: image)
        XCTAssertEqual(expected.map(\.matchedText), ["jane.doe@example.com"])
        let router = OCRFallbackRouter()
        _ = try await router.recover(automaticLanguages: true, primaryError: Self.engineError) { [TextRegion]() }
        let recovered = try await OCRProcessFallback.retrySensitiveRegions(in: image, router: router)
        XCTAssertEqual(recovered, expected)
    }

    func testSuccessfulRecognitionDoesNotLaunchHelper() async throws {
        let regions = try await OCRProcessFallback.recognize(
            image: makeImage(), languages: nil, level: .accurate, detectURLs: false,
            run: { _, _, _, _ in
                [TextRegion(text: "recognized", boundingBox: .zero, confidence: 1)]
            },
            retry: { _, _, _, _ in
                XCTFail("Successful OCR must not launch a helper")
                return []
            }
        )
        XCTAssertEqual(regions.map(\.text), ["recognized"])
    }

    func testEngineFailureRetriesWithTheRequestedOptionsAndPreservesRegions() async throws {
        let regions = try await OCRProcessFallback.recognize(
            image: makeImage(), languages: nil, level: .accurate, detectURLs: true,
            run: { _, _, _, _ in throw Self.engineError },
            retry: { image, languages, level, detectURLs in
                XCTAssertEqual(image.width, 8)
                XCTAssertNil(languages)
                XCTAssertEqual(level, .accurate)
                XCTAssertTrue(detectURLs)
                return [TextRegion(
                    text: "https://example.com", boundingBox: CGRect(x: 1, y: 2, width: 3, height: 4),
                    confidence: 0.9, isURL: true
                )]
            }
        )
        let region = try XCTUnwrap(regions.first)
        XCTAssertEqual(region.text, "https://example.com")
        XCTAssertEqual(region.boundingBox, CGRect(x: 1, y: 2, width: 3, height: 4))
        XCTAssertEqual(region.confidence, 0.9)
        XCTAssertTrue(region.isURL)
    }

    func testUnrelatedErrorDoesNotLaunchHelper() async throws {
        do {
            _ = try await OCRProcessFallback.recognize(
                image: makeImage(), languages: nil, level: .fast, detectURLs: false,
                run: { _, _, _, _ in throw NSError(domain: "OtherOCRFailure", code: 42) },
                retry: { _, _, _, _ in
                    XCTFail("Unrelated failures must not launch a helper")
                    return []
                }
            )
            XCTFail("Expected the original error")
        } catch {
            XCTAssertEqual((error as NSError).domain, "OtherOCRFailure")
            XCTAssertEqual((error as NSError).code, 42)
        }
    }

    func testHelperFailurePropagatesWithoutAnotherRetry() async throws {
        do {
            _ = try await OCRProcessFallback.recognize(
                image: makeImage(), languages: nil, level: .accurate, detectURLs: false,
                run: { _, _, _, _ in throw Self.engineError },
                retry: { _, _, _, _ in throw NSError(domain: "HelperFailure", code: 2) }
            )
            XCTFail("Expected helper failure")
        } catch {
            XCTAssertEqual((error as NSError).domain, "HelperFailure")
            XCTAssertEqual((error as NSError).code, 2)
        }
    }

    func testFreshHelperProcessReturnsRegionsForBlankImage() async throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 640, height: 160, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 160))
        let regions = try await OCRProcessFallback.recognize(
            image: XCTUnwrap(context.makeImage()), languages: nil, level: .accurate, detectURLs: false,
            run: { _, _, _, _ in throw Self.engineError }
        )
        XCTAssertTrue(regions.isEmpty)
    }

    private func makeImage() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}
