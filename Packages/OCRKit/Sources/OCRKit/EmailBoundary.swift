import CoreGraphics
import Foundation
import Vision

extension SensitiveDataDetector {
    /// Vision can join nearby words to an address. Only shrink a mask where a local
    /// reading restores spaces without changing the text and the pixels confirm a gap.
    static func verifyEmailBoundary(
        _ region: SensitiveRegion, prefix: String, in image: CGImage, languages: [String]?
    ) -> SensitiveRegion {
        let box = region.boundingBox
        let gaps = wordGaps(in: image, box: box)
        let leadingDigits = !prefix.isEmpty && prefix.allSatisfy(\.isNumber)
        guard leadingDigits || !gaps.words.isEmpty || gaps.leftPadding != nil || gaps.rightPadding != nil else {
            return region
        }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let tile = box.insetBy(dx: -3 * box.height, dy: -box.height).intersection(bounds)
        guard let crop = image.cropping(to: tile),
              let lines = try? TiledTextRequest.read(crop, tile: tile, configure: { request in
                  if let languages { request.recognitionLanguages = languages }
                  request.automaticallyDetectsLanguage = languages == nil
                  request.usesLanguageCorrection = !leadingDigits
              }) else { return region }

        for line in lines {
            guard line.box.contains(CGPoint(x: box.midX, y: box.midY)),
                  let candidate = line.observation.topCandidates(1).first,
                  candidate.string.filter({ !$0.isWhitespace }).contains(region.matchedText) else { continue }
            for match in detectMatches(in: candidate.string, kinds: [.email]) {
                guard let word = try? candidate.boundingBox(for: match.range), !word.boundingBox.isEmpty else { continue }
                let corrected = line.pixelRect(word.boundingBox)
                // Wide tracking can split off the first digits of the local part.
                // Extend only when the isolated read joins exactly those digits back.
                if leadingDigits, match.matchedText == prefix + region.matchedText, corrected.minX < box.minX {
                    let full = Self.region(for: match, box: corrected, imageSize: bounds.size)
                    return SensitiveRegion(kind: .email, matchedText: full.matchedText,
                                           boundingBox: box.union(full.boundingBox))
                }
                guard region.matchedText.contains(match.matchedText) else { continue }
                var left = box.minX, right = box.maxX
                // With the same complete address, trim only padding that
                // crosses a blank gap confirmed in both readings.
                if region.matchedText == match.matchedText {
                    if let gap = gaps.leftPadding, gap.contains(corrected.minX),
                       candidate.string[..<match.range.lowerBound].last?.isWhitespace == true {
                        left = gap.lowerBound
                    }
                    if let gap = gaps.rightPadding, gap.contains(corrected.maxX),
                       candidate.string[match.range.upperBound...].first?.isWhitespace == true {
                        right = gap.upperBound
                    }
                    if left == box.minX, right == box.maxX { continue }
                }
                if !region.matchedText.hasPrefix(match.matchedText) {
                    if prefix.isEmpty, region.matchedText.drop(while: \.isNumber).hasPrefix(match.matchedText) {
                        continue
                    }
                    guard let gap = gaps.words.first(where: { $0.contains(corrected.minX) }) else { continue }
                    left = gap.upperBound - horizontalPadding
                }
                if !region.matchedText.hasSuffix(match.matchedText) {
                    guard let gap = gaps.words.first(where: { $0.contains(corrected.maxX) }) else { continue }
                    right = gap.lowerBound + horizontalPadding
                }
                guard right > left else { continue }
                let mask = CGRect(x: left, y: box.minY, width: right - left, height: box.height)
                return SensitiveRegion(kind: .email, matchedText: match.matchedText, boundingBox: mask)
            }
        }
        return region
    }

    private struct WordGaps {
        var words: [ClosedRange<CGFloat>] = []
        var leftPadding: ClosedRange<CGFloat>?
        var rightPadding: ClosedRange<CGFloat>?
    }

    /// Only count uninterrupted background columns inside the word. Use a small
    /// crop so this check never decodes another full-sized screenshot buffer.
    private static func wordGaps(in image: CGImage, box: CGRect) -> WordGaps {
        let width = Int(box.width), height = Int(box.height)
        var gaps = WordGaps()
        guard width > 0, height > 0, width <= 2000, height <= 200, let crop = image.cropping(to: box),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ), let data = context.data else { return gaps }
        context.draw(crop, in: CGRect(origin: .zero, size: box.size))
        let pixels = data.bindMemory(to: UInt32.self, capacity: width * height)
        let background = pixels[0]
        let minimum = max(6, Int(ceil(box.height / 3)))
        let padding = Int(horizontalPadding)
        var start = 0
        for x in 0..<width {
            if (0..<height).allSatisfy({ pixels[$0 * width + x] == background }) { continue }
            if start > 0, x - start >= padding {
                let gap = (box.minX + CGFloat(start))...(box.minX + CGFloat(x))
                if x - start >= minimum { gaps.words.append(gap) }
                if start < padding, box.minX > 0 { gaps.leftPadding = gap }
                if x > width - padding, box.maxX < CGFloat(image.width) { gaps.rightPadding = gap }
            }
            start = x + 1
        }
        return gaps
    }
}
