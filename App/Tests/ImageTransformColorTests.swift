import AnnotationKit
import CoreGraphics
import ImageIO
import SharedKit
import UniformTypeIdentifiers
import XCTest
@testable import Capso

final class ImageTransformColorTests: XCTestCase {
    func testHalfFloatTIFFPreservesExtendedRange() throws {
        // IEEE 754 binary16 values, including a red highlight four times reference white.
        let one: UInt16 = 0x3c00, half: UInt16 = 0x3800, four: UInt16 = 0x4400
        let source = try image(
            width: 3, height: 2, space: CGColorSpace.extendedLinearDisplayP3,
            info: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
                | CGBitmapInfo.floatComponents.rawValue,
            samples: [
                four, half, 0, one, 0, one, 0, one, 0, 0, one, one,
                0, half, 0, half, half, 0, 0, half, 0, 0, 0, 0
            ]
        )
        let decoded = try read(source, as: .tiff)
        XCTAssertEqual(decoded.bitsPerComponent, 16)
        XCTAssertTrue(decoded.bitmapInfo.contains(.floatComponents))
        XCTAssertTrue(CGColorSpaceUsesExtendedRange(try XCTUnwrap(decoded.colorSpace)))
        try assertOrientations(of: decoded)
        try assertOrientations(of: XCTUnwrap(CGImageCreateCopyWithContentHeadroom(4, source)))
    }

    func testLinearPNGPreservesDarkStepsWithAndWithoutAlpha() throws {
        for channels in [3, 4] {
            let values: [UInt16] = (0...256).flatMap { x in
                let v = UInt16(x * 4)
                return channels == 4 ? [v, v, v, UInt16.max] : [v, v, v]
            }
            let alpha: CGImageAlphaInfo = channels == 4 ? .premultipliedLast : .none
            let source = try image(
                width: 257, height: 1, space: CGColorSpace.linearDisplayP3,
                info: alpha.rawValue | CGBitmapInfo.byteOrder16Little.rawValue, samples: values, channels: channels
            )
            let decoded = try read(source, as: .png)
            XCTAssertEqual(decoded.bitsPerComponent, 16)
            try assertOrientations(of: decoded)
        }
    }

    func testCMYKTIFFPreservesInksAcrossDiagonalUndo() throws {
        let source = try image(
            width: 19, height: 11, space: CGColorSpace.genericCMYK, info: CGImageAlphaInfo.none.rawValue,
            samples: (0..<(19 * 11 * 4)).map { UInt8(truncatingIfNeeded: $0 * 37) }
        )
        let decoded = try read(source, as: .tiff)
        XCTAssertEqual(decoded.colorSpace?.model, .cmyk)
        try assertOrientations(of: decoded)
    }

    func testRGB48PreservesAllSixBytesAcrossPaddedRowsAndOffsetCrops() throws {
        let width = 137, height = 71
        let samples = (0..<((width * 3 + 5) * height)).map { UInt16(truncatingIfNeeded: $0 * 997) }
        let parent = try image(
            width: width, height: height, space: CGColorSpace.linearDisplayP3,
            info: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.byteOrder16Little.rawValue,
            samples: samples, channels: 3
        )
        try assertOrientations(of: parent)
        let visible = try pixels(of: parent)
        let crop = try XCTUnwrap(parent.cropping(to: CGRect(x: 3, y: 2, width: 131, height: 67)))
        try assertOrientations(of: crop, visible: visible[2...68].map { Array($0[3...133]) })
    }

    func testPaddedStraightAlphaAndOffsetCropsKeepVisiblePixels() throws {
        var samples = Array(UInt8(0)..<160)
        samples[2 * 32 + 3 * 4 + 3] = 0 // Invisible RGB still belongs to this pixel.
        let parent = try image(
            width: 7, height: 5, space: CGColorSpace.displayP3, info: CGImageAlphaInfo.last.rawValue, samples: samples
        )
        try assertOrientations(of: parent)
        let original = try pixels(of: parent)
        let crop = try XCTUnwrap(parent.cropping(to: CGRect(x: 2, y: 1, width: 4, height: 3)))
        try assertOrientations(of: crop, visible: original[1...3].map { Array($0[2...5]) })
    }

    func testTightlyPackedImageKeepsItsAttachedMask() throws {
        let source = try image(
            width: 3, height: 2, space: CGColorSpace.displayP3, info: CGImageAlphaInfo.premultipliedLast.rawValue,
            samples: [UInt8](repeating: 255, count: 24)
        )
        let mask = try XCTUnwrap(CGImage(
            maskWidth: 3, height: 2, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: 3,
            provider: try XCTUnwrap(CGDataProvider(data: Data([0, 255, 0, 0, 0, 255]) as CFData)),
            decode: nil, shouldInterpolate: false
        ))
        let white = Data(repeating: 255, count: 4)
        let clear = Data(repeating: 0, count: 4)
        let masked = try XCTUnwrap(source.masking(mask))
        try assertOrientations(of: masked, visible: [[white, clear, white], [white, white, clear]])

        // A separate mask can also add transparency to pixels with no alpha channel.
        let opaque = try image(
            width: 3, height: 2, space: CGColorSpace.displayP3, info: CGImageAlphaInfo.noneSkipLast.rawValue,
            samples: [UInt8](repeating: 255, count: 24)
        )
        let composite = try XCTUnwrap(opaque.masking(mask))
        let flipped = try XCTUnwrap(CropImageTransform.flipHorizontal.apply(to: composite))
        XCTAssertEqual(try pixels(of: flipped), [[white, clear, white], [clear, white, white]])
    }

    @MainActor
    func testInvalidMappingLeavesSourceAndUndoStackIntact() throws {
        let source = try image(
            width: 2, height: 2, space: CGColorSpace.displayP3, info: CGImageAlphaInfo.last.rawValue,
            samples: Array(UInt8(0)..<16)
        )
        let suite = "ImageTransformColorTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let size = CGSize(width: 2, height: 2)
        let document = AnnotationDocument(imageSize: size)
        let editor = AnnotationToolSession(document: document, sourceImage: source, defaults: defaults)
        // The bounding box alone cannot distinguish this shear from a valid square rotation.
        let invalid = CGAffineTransform(a: 0.5, b: 0, c: 0.5, d: 1, tx: 0, ty: 0)
        document.replaceImage(size: size, transform: invalid.inverted())
        editor.undo()
        XCTAssertTrue(editor.sourceImage === source)
        XCTAssertTrue(document.canUndo)
        XCTAssertFalse(document.canRedo)
    }

    private func image<T>(
        width: Int, height: Int, space: CFString, info: UInt32, samples: [T], channels: Int = 4
    ) throws -> CGImage {
        let data = samples.withUnsafeBytes { Data($0) }
        let bits = MemoryLayout<T>.size * 8
        return try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: bits, bitsPerPixel: bits * channels,
            bytesPerRow: data.count / height, space: try XCTUnwrap(CGColorSpace(name: space)),
            bitmapInfo: CGBitmapInfo(rawValue: info), provider: try XCTUnwrap(CGDataProvider(data: data as CFData)),
            decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    private func read(_ image: CGImage, as type: UTType) throws -> CGImage {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(for: type)
        // ImageIO may reopen this URL when the test inspects the decoded pixel provider.
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return try XCTUnwrap(ImageFileReader.image(at: url))
    }

    private func pixels(of image: CGImage) throws -> [[Data]] {
        let data = try XCTUnwrap(image.dataProvider?.data) as Data
        let step = image.bitsPerPixel / 8
        return (0..<image.height).map { y in
            (0..<image.width).map { x in
                let offset = y * image.bytesPerRow + x * step
                return data.subdata(in: offset..<(offset + step))
            }
        }
    }

    private func assertOrientations(of image: CGImage, visible: [[Data]]? = nil) throws {
        let original = try visible ?? pixels(of: image)
        let h = CropImageTransform.flipHorizontal, r = CropImageTransform.rotate90CCW
        for steps in [[h], [r], [r, r], [r, r, r], [r, r, h], [h, r], [r, h]] {
            var preview = image
            var expected = original
            var mapping = CGAffineTransform.identity
            for step in steps {
                mapping = mapping.concatenating(step.mapping(in: CGSize(width: preview.width, height: preview.height)))
                preview = try XCTUnwrap(step.apply(to: preview))
                switch step {
                case .flipHorizontal: expected = expected.map { Array($0.reversed()) }
                case .rotate90CCW: expected = expected[0].indices.reversed().map { x in expected.map { $0[x] } }
                }
            }
            let restored = try XCTUnwrap(ImageTransforms.apply(mapping.inverted(), to: preview))
            let redone = try XCTUnwrap(ImageTransforms.apply(mapping, to: restored))
            for (result, reference) in [(preview, expected), (restored, original), (redone, expected)] {
                XCTAssertEqual(result.colorSpace, image.colorSpace)
                XCTAssertEqual(result.bitmapInfo, image.bitmapInfo)
                XCTAssertEqual(result.bitsPerComponent, image.bitsPerComponent)
                XCTAssertEqual(result.bitsPerPixel, image.bitsPerPixel)
                XCTAssertEqual(result.contentHeadroom, image.contentHeadroom)
                XCTAssertTrue(try pixels(of: result) == reference, "Pixel bytes or dimensions changed for \(steps)")
            }
        }
    }
}
