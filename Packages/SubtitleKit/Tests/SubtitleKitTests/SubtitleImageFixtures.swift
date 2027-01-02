import CoreGraphics
import Testing

func makeBitmapContext(
    width: Int, height: Int,
    bitmapInfo: UInt32 = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
) throws -> CGContext {
    try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: bitmapInfo
    ))
}

/// Sample an opaque pixel using the same top-left coordinates as the image stack.
func samplePixel(_ image: CGImage, x: Int, y: Int) -> (r: UInt8, b: UInt8) {
    let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))!
    let context = try! makeBitmapContext(width: 1, height: 1)
    context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let bytes = context.data!.assumingMemoryBound(to: UInt8.self)
    return (bytes[0], bytes[2])
}
