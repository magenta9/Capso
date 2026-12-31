import CoreGraphics
import Foundation
import Vision

/// A recognized line and the part of the image it was read from.
struct RecognizedLine {
    let observation: VNRecognizedTextObservation
    let tile: CGRect

    var box: CGRect { pixelRect(observation.boundingBox) }

    /// The box of a slanted line is taller than its text.
    var textHeight: CGFloat {
        let top = observation.topLeft, bottom = observation.bottomLeft
        return hypot((top.x - bottom.x) * tile.width, (top.y - bottom.y) * tile.height)
    }

    /// Converts a box Vision reported for this line to top-left image coordinates.
    func pixelRect(_ box: CGRect) -> CGRect {
        TextRecognizer.pixelRect(fromVision: box, imageSize: tile.size)
            .offsetBy(dx: tile.minX, dy: tile.minY)
    }

    /// A slanted line's axis-aligned box can enclose unrelated text.
    func outline(padding: CGFloat) -> CGPath {
        func point(_ p: CGPoint, _ dx: CGFloat, _ dy: CGFloat) -> CGPoint {
            CGPoint(x: tile.minX + p.x * tile.width + dx, y: tile.maxY - p.y * tile.height + dy)
        }
        let path = CGMutablePath()
        path.move(to: point(observation.topLeft, -padding, -padding))
        path.addLine(to: point(observation.topRight, padding, -padding))
        path.addLine(to: point(observation.bottomRight, padding, padding))
        path.addLine(to: point(observation.bottomLeft, -padding, padding))
        path.closeSubpath()
        return path
    }
}

/// Vision shrinks an image to a fixed size to look for text, so when the text is small
/// for the image it is misread or missed, sometimes all of it. Such images are read
/// again in tiles.
enum TiledTextRequest {
    struct Reading {
        var lines: [RecognizedLine] = []
        // An edge cut can contain a whole field even if it is unsuitable for text layout.
        var fallback: [RecognizedLine] = []
    }

    /// 13 px text is still found in an image this size, but not in one of 1400 px.
    private static let minimumTileSize = 1200
    /// Larger images may hold smaller text than the lines found so far.
    private static let maximumTileSize = 2000
    /// The image size, in heights of its smallest line, up to which text is read reliably.
    private static let readableLineHeights: CGFloat = 60
    /// Taller than a line of text, so a line cut by one tile is whole in the next.
    private static let overlap = 100
    private static let linePadding: CGFloat = 2

    static func perform(on image: CGImage, configure: (VNRecognizeTextRequest) -> Void) throws -> Reading {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let wholeImageLines = try read(image, tile: bounds, configure: configure)
        let smallestLine = wholeImageLines.map(\.textHeight).min() ?? 0
        let tileSize = min(max(minimumTileSize, Int(smallestLine * readableLineHeights)), maximumTileSize)
        guard max(image.width, image.height) > tileSize else { return Reading(lines: wholeImageLines) }

        // Allow small rounding errors at the edge. A far out-of-bounds line
        // can be a whole column mistaken for a diagonal stroke.
        let paddedBounds = bounds.insetBy(dx: -linePadding, dy: -linePadding)
        var reading = Reading()
        for line in wholeImageLines {
            if line.box.width > CGFloat(tileSize) * 2 / 3, paddedBounds.contains(line.box) {
                reading.lines.append(line)
            } else {
                reading.fallback.append(line)
            }
        }
        var y = 0
        while true {
            var nextY = y + tileSize - overlap
            var x = 0
            while true {
                var nextX = x + tileSize - overlap
                let tile = CGRect(x: x, y: y, width: tileSize, height: tileSize).intersection(bounds)
                if let unread = painting(over: reading.lines, in: image, tile: tile) {
                    for line in try read(unread, tile: tile, configure: configure) {
                        let box = line.box
                        // A line cut between two words ends a space before the edge.
                        let isCutAtRight = tile.maxX < bounds.maxX && box.maxX > tile.maxX - line.textHeight
                        let isCutAtBottom = tile.maxY < bounds.maxY && box.maxY > tile.maxY - 3
                        // Start the next tile at a line this one cuts, unless that hardly moves it.
                        if isCutAtRight, box.minX > tile.minX + tile.width / 3 {
                            nextX = min(nextX, Int(box.minX) - 4)
                            reading.fallback.append(line)
                        } else if isCutAtBottom, box.minY > tile.minY + tile.height / 3 {
                            nextY = min(nextY, Int(box.minY) - 4)
                            reading.fallback.append(line)
                        } else {
                            reading.lines.append(line)
                        }
                    }
                }
                if tile.maxX == bounds.maxX { break }
                x = nextX
            }
            if y + tileSize >= image.height { break }
            y = nextY
        }
        return reading
    }

    static func read(
        _ image: CGImage, tile: CGRect, configure: (VNRecognizeTextRequest) -> Void
    ) throws -> [RecognizedLine] {
        // Vision can report a failure here without `perform` throwing.
        var failure: Error?
        let request = VNRecognizeTextRequest { failure = $1 }
        configure(request)
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        if let failure { throw failure }
        return (request.results ?? []).map { RecognizedLine(observation: $0, tile: tile) }
    }

    /// Erase only the previously read text, leaving unrelated lines in the tile for Vision.
    private static func painting(over lines: [RecognizedLine], in image: CGImage, tile: CGRect) -> CGImage? {
        let width = Int(tile.width), height = Int(tile.height)
        guard let crop = image.cropping(to: tile),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let data = context.data else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))

        context.translateBy(x: -tile.minX, y: tile.maxY)
        context.scaleBy(x: 1, y: -1)
        context.setBlendMode(.copy)
        context.setShouldAntialias(false)
        context.interpolationQuality = .none
        for line in lines {
            let area = line.box.insetBy(dx: -linePadding, dy: -linePadding).integral.intersection(tile)
            guard !area.isEmpty else { continue }
            let corner = CGRect(x: area.minX - tile.minX, y: area.minY - tile.minY, width: 1, height: 1)
            guard let background = crop.cropping(to: corner) else { continue }
            context.saveGState()
            context.addPath(line.outline(padding: linePadding))
            context.clip()
            context.draw(background, in: area)
            context.restoreGState()
        }
        if memcmp(data, data + 4, (width * height - 1) * 4) == 0 { return nil }
        return context.makeImage()
    }
}
