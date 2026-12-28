@testable import SubtitleKit
import CoreGraphics
import Foundation
import Testing

@Suite("Subtitle screenshots")
struct SubtitleStackTests {
    @Test("Keeps the entire first frame and only the selected rows from each manual capture")
    func manualCapture() throws {
        var stack = SubtitleStack(firstFrame: frame([10, 20, 30, 40]))
        try stack.append(frame: frame([50, 60, 70, 80]), rows: 1..<3)
        try stack.append(frame: frame([50, 60, 70, 80]), rows: 1..<3)
        let image = try stack.render()
        #expect(image.width == 8)
        #expect(try rows(of: image) == [10, 20, 30, 40, 60, 70, 60, 70])
    }

    @Test("Reordering and deleting affect the exported rows without moving the first frame")
    func editStrips() throws {
        var stack = SubtitleStack(firstFrame: frame([10, 20]))
        for value: UInt8 in [30, 40, 50] {
            try stack.append(frame: frame([0, value]), rows: 1..<2)
        }
        let ids = stack.strips.map(\.id)
        stack.move(id: ids[2], by: -1)
        stack.remove(id: ids[0])
        #expect(stack.height == 4)
        #expect(try rows(of: stack.render()) == [10, 20, 50, 40])
    }

    @Test("A capture that exceeds the long image limit leaves the current result exportable")
    func outputLimit() throws {
        let tall = frame(Array(repeating: 42, count: 15_001))
        var stack = SubtitleStack(firstFrame: tall)
        try stack.append(frame: tall, rows: 0..<14_999)
        #expect(throws: SubtitleStack.Failure.limitReached) {
            try stack.append(frame: tall, rows: 0..<1)
        }
        #expect(try stack.render().height == 30_000)
    }

    @Test("Rendered P3 pixels survive edits and release of the source strips", arguments: [256, 255])
    func immutableRenderedStrips(bandHeight: Int) throws {
        let width = 512, height = 512
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let info = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )
        let rows: [UInt32] = [0x8020_3040, 0, 0xFF90_4620, 0x4010_1001]
        let original = rows.flatMap { Array(repeating: $0, count: width * height / rows.count) }
            .withUnsafeBytes { Data($0) }
        let result = try autoreleasepool {
            let provider = try #require(CGDataProvider(data: original as CFData))
            let first = try #require(CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: space, bitmapInfo: info,
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ))
            var stack = SubtitleStack(firstFrame: first)
            try stack.append(frame: first, rows: 0..<bandHeight)
            try stack.append(frame: first, rows: (height - bandHeight)..<height)
            stack.move(id: stack.strips[1].id, by: -1)
            let snapshot = try stack.render()
            stack.remove(id: stack.strips[0].id)
            try stack.append(frame: first, rows: 0..<bandHeight)
            return snapshot
        }
        let bandBytes = width * 4 * bandHeight
        let expected = original + original.suffix(bandBytes) + original.prefix(bandBytes)
        let actual = try #require(result.dataProvider?.data) as Data
        #expect(result.colorSpace == space)
        #expect(result.bitmapInfo == info)
        #expect(actual == expected)
    }

    private func frame(_ values: [UInt8]) -> CGImage {
        let width = 8
        let pixels: [UInt8] = values.flatMap { Array(repeating: [$0, $0, $0, UInt8.max], count: width).flatMap { $0 } }
        return CGImage(
            width: width, height: values.count, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: Data(pixels) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private func rows(of image: CGImage) throws -> [UInt8] {
        let data = try #require(image.dataProvider?.data)
        let bytes = try #require(CFDataGetBytePtr(data))
        return (0..<image.height).map { bytes[$0 * image.bytesPerRow + 1] }
    }
}
