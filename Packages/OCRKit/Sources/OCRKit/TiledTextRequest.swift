import CoreGraphics
import Foundation
import Vision

/// Vision reports coordinates relative to the image that produced an observation.
struct RecognizedLine {
    let observation: VNRecognizedTextObservation
    let tile: CGRect
    let box: CGRect
    let level: RecognitionLevel

    init(observation: VNRecognizedTextObservation, tile: CGRect, level: RecognitionLevel = .accurate) {
        self.observation = observation
        self.tile = tile
        self.level = level
        box = TextRecognizer.pixelRect(fromVision: observation.boundingBox, imageSize: tile.size)
            .offsetBy(dx: tile.minX, dy: tile.minY)
    }

    var textHeight: CGFloat {
        let top = observation.topLeft, bottom = observation.bottomLeft
        return hypot((top.x - bottom.x) * tile.width, (top.y - bottom.y) * tile.height)
    }

    func pixelRect(_ box: CGRect) -> CGRect {
        TextRecognizer.pixelRect(fromVision: box, imageSize: tile.size)
            .offsetBy(dx: tile.minX, dy: tile.minY)
    }

    /// A slanted line's axis-aligned box can enclose unrelated text.
    func outline(padding: CGFloat = 0) -> CGPath {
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

    func overlaps(_ other: RecognizedLine) -> Bool {
        let a = box, b = other.box
        let overlap = a.intersection(b)
        guard overlap.width >= min(a.width, b.width) / 2, overlap.height >= min(a.height, b.height) / 2 else {
            return false
        }
        return outline().contains(CGPoint(x: b.midX, y: b.midY))
            || other.outline().contains(CGPoint(x: a.midX, y: a.midY))
    }

    func isFragment(of original: RecognizedLine) -> Bool {
        if box.width < original.box.width * 2 / 3 { return true }
        // Full-image boxes can be wider even for the same words. Require
        // evidence of lost text before replacing a nearly full-width read.
        guard box.width < original.box.width,
              let part = observation.topCandidates(1).first?.string,
              let whole = original.observation.topCandidates(1).first?.string, part != whole else { return false }
        if box.width + textHeight / 2 < original.box.width, whole.contains(part) { return true }
        // A truncated address can still be valid, with different casing or
        // a misread glyph. Compare the confirmed fields, not just the strings.
        let originals = SensitiveDataDetector.detectMatches(in: whole)
        guard !originals.isEmpty else { return false }
        let details = SensitiveDataDetector.detectMatches(in: part)
        return originals.contains { original in
            !details.contains { $0.kind == original.kind && $0.matchedText.count >= original.matchedText.count }
        }
    }
}

enum TiledTextRequest {
    struct Reading {
        let lines: [RecognizedLine]
        let deferred: [RecognizedLine]
        let error: (any Error)?
    }

    /// 13 px text is still found in an image this size, but not in one of 1400 px.
    private static let minimumTileSize = 1200
    /// Larger images may hold smaller text than the lines found so far.
    private static let maximumTileSize = 2000
    /// The image size, in heights of its smallest line, up to which text is read reliably.
    private static let readableLineHeights: CGFloat = 60
    /// Taller than a line of text, so a line cut by one tile is whole in the next.
    private static let overlap = 100

    static func readTiles(
        for whole: [RecognizedLine],
        in image: CGImage,
        cancellation: VisionRequestCancellationState,
        read: (CGImage, CGRect) throws -> [RecognizedLine]
    ) throws -> Reading? {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let smallestLine = whole.lazy.map(\.textHeight).min() ?? 0
        let tileSize = min(max(minimumTileSize, Int(smallestLine * readableLineHeights)), maximumTileSize)
        guard max(image.width, image.height) > tileSize else { return nil }

        // A line longer than the next tile's usable width must survive from the first pass.
        var lines = whole.filter { $0.box.width > CGFloat(tileSize) * 2 / 3 }
        let preserved = lines.count
        // A cut line can already contain complete fields. Keep it for
        // redaction only, outside the layout and overlap painting passes.
        var deferred: [RecognizedLine] = []
        func reading(error: (any Error)? = nil) -> Reading {
            Reading(lines: Array(lines.dropFirst(preserved)), deferred: deferred, error: error)
        }
        var y = 0
        while true {
            var nextY = y + tileSize - overlap
            var x = 0
            while true {
                if cancellation.isCancelled { throw CancellationError() }
                var nextX = x + tileSize - overlap
                let tile = CGRect(x: x, y: y, width: tileSize, height: tileSize).intersection(bounds)
                let observations: [RecognizedLine]
                do {
                    observations = try autoreleasepool {
                        guard let unread = painting(over: lines, in: image, tile: tile) else { return [] }
                        return try read(unread, tile)
                    }
                } catch {
                    if cancellation.isCancelled || error is CancellationError { throw CancellationError() }
                    return reading(error: error)
                }
                for line in observations {
                    let box = line.box
                    // A line cut between two words ends a space before the edge.
                    let isCutAtRight = tile.maxX < bounds.maxX && box.maxX > tile.maxX - line.textHeight
                    let isCutAtBottom = tile.maxY < bounds.maxY && box.maxY > tile.maxY - 3
                    // Start the next tile at a line this one cuts, unless that hardly moves it.
                    if isCutAtRight, box.minX > tile.minX + tile.width / 3 {
                        nextX = min(nextX, Int(box.minX) - 4)
                        deferred.append(line)
                    } else if isCutAtBottom, box.minY > tile.minY + tile.height / 3 {
                        nextY = min(nextY, Int(box.minY) - 4)
                        deferred.append(line)
                    } else {
                        lines.append(line)
                    }
                }
                if tile.maxX == bounds.maxX { break }
                x = nextX
            }
            if y + tileSize >= image.height { break }
            y = nextY
        }
        return reading()
    }

    /// Restore missed or truncated lines by position. A fragment may even have
    /// a misread character, so its text need not be a substring of the original.
    static func reconcile(_ tiles: [RecognizedLine], with whole: [RecognizedLine]) -> [RecognizedLine] {
        var lines = tiles
        var restored: [RecognizedLine] = []
        for line in whole {
            let matches = lines.indices.filter { line.overlaps(lines[$0]) }
            if matches.allSatisfy({ lines[$0].isFragment(of: line) }) {
                for index in matches.reversed() { lines.remove(at: index) }
                restored.append(line)
            }
        }
        lines.append(contentsOf: restored)
        return lines
    }

    /// Cover previous reads in the overlap before testing for blank backgrounds.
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
            let area = line.box.insetBy(dx: -2, dy: -2).integral.intersection(tile)
            guard !area.isEmpty else { continue }
            let corner = CGRect(x: area.minX - tile.minX, y: area.minY - tile.minY, width: 1, height: 1)
            guard let background = crop.cropping(to: corner) else { continue }
            context.saveGState()
            context.addPath(line.outline(padding: 2))
            context.clip()
            context.draw(background, in: area)
            context.restoreGState()
        }
        if memcmp(data, data + 4, (width * height - 1) * 4) == 0 { return nil }
        if isFaintGrid(data, width: width, height: height) { return nil }
        return context.makeImage()
    }

    /// Only skip exact, evenly spaced one-pixel rules. A single different pixel,
    /// even one with less contrast than the grid, must still reach Vision.
    private static func isFaintGrid(_ data: UnsafeMutableRawPointer, width: Int, height: Int) -> Bool {
        guard min(width, height) >= overlap else { return false }
        typealias Pixel = SIMD4<UInt8>
        let pixels = data.bindMemory(to: Pixel.self, capacity: width * height)
        let rowBytes = width * 4
        // At most one of the first three rows or columns can be a rule.
        let pattern = memcmp(pixels, pixels + width, rowBytes) == 0 ? pixels : pixels + 2 * width
        let column = pattern[0] == pattern[1] ? 0 : 2
        let background = pattern[column]
        guard background[3] == 255 else { return false }
        var rule: Pixel?

        func regular(_ length: Int, pixel: (Int) -> Pixel) -> Bool {
            var positions: [Int] = []
            for i in 0..<length {
                let color = pixel(i)
                if color == background { continue }
                if let rule {
                    guard color == rule else { return false }
                } else {
                    guard color[3] == 255,
                          (0..<3).allSatisfy({ abs(Int(color[$0]) - Int(background[$0])) <= 16 }) else { return false }
                    rule = color
                }
                positions.append(i)
            }
            if positions.isEmpty { return true }
            guard positions.count >= 3 else { return false }
            let step = positions[1] - positions[0]
            guard step >= 8, positions[0] < step, positions[0] + positions.count * step >= length else { return false }
            return positions.enumerated().allSatisfy { $1 == positions[0] + $0 * step }
        }

        guard regular(width, pixel: { pattern[$0] }),
              regular(height, pixel: { pixels[$0 * width + column] }), rule != nil else { return false }
        for y in 0..<height {
            let row = pixels + y * width
            if row[column] == background {
                if memcmp(row, pattern, rowBytes) != 0 { return false }
            } else if memcmp(row, row + 1, rowBytes - 4) != 0 {
                return false
            }
        }
        return true
    }
}
