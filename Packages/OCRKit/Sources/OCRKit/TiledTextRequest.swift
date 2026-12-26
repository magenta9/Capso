import CoreGraphics
import Foundation
import Vision

/// Vision reports coordinates relative to the image that produced an observation.
struct RecognizedLine {
    let observation: VNRecognizedTextObservation
    let tile: CGRect

    var box: CGRect { pixelRect(observation.boundingBox) }

    var textHeight: CGFloat {
        let top = observation.topLeft, bottom = observation.bottomLeft
        return hypot((top.x - bottom.x) * tile.width, (top.y - bottom.y) * tile.height)
    }

    func pixelRect(_ box: CGRect) -> CGRect {
        TextRecognizer.pixelRect(fromVision: box, imageSize: tile.size)
            .offsetBy(dx: tile.minX, dy: tile.minY)
    }
}

enum TiledTextRequest {
    /// 13 px text is still found in an image this size, but not in one of 1400 px.
    private static let minimumTileSize = 1200
    /// Larger images may hold smaller text than the lines found so far.
    private static let maximumTileSize = 2000
    /// The image size, in heights of its smallest line, up to which text is read reliably.
    private static let readableLineHeights: CGFloat = 60
    /// Taller than a line of text, so a line cut by one tile is whole in the next.
    private static let overlap = 100

    static func refine(
        _ observations: [VNRecognizedTextObservation],
        in image: CGImage,
        cancellation: VisionRequestCancellationState,
        accurate: Bool,
        read: (CGImage) throws -> [VNRecognizedTextObservation]
    ) throws -> [RecognizedLine] {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let whole = observations.map { RecognizedLine(observation: $0, tile: bounds) }

        guard accurate else { return whole }
        let smallestLine = whole.lazy.map(\.textHeight).min() ?? 0
        let tileSize = min(max(minimumTileSize, Int(smallestLine * readableLineHeights)), maximumTileSize)
        guard max(image.width, image.height) > tileSize else { return whole }

        // A line longer than the next tile's usable width must survive from the first pass.
        var lines = whole.filter { $0.box.width > CGFloat(tileSize) * 2 / 3 }
        var y = 0
        while true {
            var nextY = y + tileSize - overlap
            var x = 0
            while true {
                if cancellation.isCancelled { throw CancellationError() }
                var nextX = x + tileSize - overlap
                let tile = CGRect(x: x, y: y, width: tileSize, height: tileSize).intersection(bounds)
                try autoreleasepool {
                    guard let unread = painting(over: lines, in: image, tile: tile) else { return }
                    for observation in try read(unread) {
                        let line = RecognizedLine(observation: observation, tile: tile)
                        let box = line.box
                        // A line cut between two words ends a space before the edge.
                        let isCutAtRight = tile.maxX < bounds.maxX && box.maxX > tile.maxX - line.textHeight
                        let isCutAtBottom = tile.maxY < bounds.maxY && box.maxY > tile.maxY - 3
                        // Start the next tile at a line this one cuts, unless that hardly moves it.
                        if isCutAtRight, box.minX > tile.minX + tile.width / 3 {
                            nextX = min(nextX, Int(box.minX) - 4)
                        } else if isCutAtBottom, box.minY > tile.minY + tile.height / 3 {
                            nextY = min(nextY, Int(box.minY) - 4)
                        } else {
                            lines.append(line)
                        }
                    }
                }
                if tile.maxX == bounds.maxX { break }
                x = nextX
            }
            if y + tileSize >= image.height { break }
            y = nextY
        }
        // A tile may miss something the first pass could see. Compare positions,
        // since two identical strings at different locations are separate lines.
        let covered = lines.map(\.box)
        for line in whole {
            let box = line.box
            let seen = covered.contains { other in
                let overlap = box.intersection(other)
                return overlap.width >= min(box.width, other.width) / 2
                    && overlap.height >= min(box.height, other.height) / 2
            }
            if !seen { lines.append(line) }
        }
        return lines
    }

    /// Cover previous reads in the overlap. Uniform tiles can skip Vision entirely.
    private static func painting(over lines: [RecognizedLine], in image: CGImage, tile: CGRect) -> CGImage? {
        let width = Int(tile.width), height = Int(tile.height)
        guard let crop = image.cropping(to: tile),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let data = context.data else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))

        let pixels = data.bindMemory(to: UInt32.self, capacity: width * height)
        for line in lines {
            let area = line.box.insetBy(dx: -2, dy: -2).integral.intersection(tile)
            guard !area.isEmpty else { continue }
            let left = Int(area.minX - tile.minX), top = Int(area.minY - tile.minY)
            let background = pixels[top * width + left]
            for row in top..<(top + Int(area.height)) {
                (pixels + row * width + left).update(repeating: background, count: Int(area.width))
            }
        }
        let isBlank = memcmp(pixels, pixels + 1, (width * height - 1) * 4) == 0
        return isBlank ? nil : context.makeImage()
    }
}
