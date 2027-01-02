import AppKit
import HistoryKit
import XCTest

final class HistoryThumbnailTests: XCTestCase {
    func testExtremeAspectRatiosStayBoundedAndNonempty() throws {
        for (width, height) in [(48, 3200), (3200, 1)] {
            let context = try XCTUnwrap(CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            let image = try XCTUnwrap(context.makeImage())
            let data = try XCTUnwrap(ThumbnailGenerator.generateThumbnail(from: image))
            let thumbnail = try XCTUnwrap(NSBitmapImageRep(data: data))
            XCTAssertTrue((1...1280).contains(thumbnail.pixelsHigh))
            XCTAssertTrue((1...640).contains(thumbnail.pixelsWide))
        }
    }

    func testThumbnailSupportsTwoPixelsPerPointAtMaximumWidth() throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 1280, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        let data = try XCTUnwrap(ThumbnailGenerator.generateThumbnail(from: image))
        let thumbnail = try XCTUnwrap(NSBitmapImageRep(data: data))
        XCTAssertGreaterThanOrEqual(thumbnail.pixelsWide, 640)
    }
}
