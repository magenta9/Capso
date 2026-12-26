import Accelerate
import CoreGraphics
import Foundation

/// Immutable, straight RGBA pixels from one frozen display.
public struct SelectionSnapPixels: Sendable {
    private let bytes: Data
    private let rowBytes: Int
    private let width: Int
    private let height: Int
    private let screenSize: CGSize
    private let scale: CGSize

    public init?(image: CGImage, screenSize: CGSize) {
        scale = CGSize(
            width: CGFloat(image.width) / screenSize.width,
            height: CGFloat(image.height) / screenSize.height
        )
        let source = image.colorSpace
        guard scale.width.isFinite, scale.width > 0, scale.height.isFinite, scale.height > 0,
              let space = source?.model == .rgb ? source : CGColorSpace(name: CGColorSpace.sRGB),
              let format = vImage_CGImageFormat(
                  bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: space,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
              ),
              let buffer = try? vImage_Buffer(cgImage: image, format: format)
        else { return nil }
        width = image.width
        height = image.height
        self.screenSize = screenSize
        rowBytes = buffer.rowBytes
        // Take ownership of vImage's allocation so copies share immutable storage.
        bytes = Data(bytesNoCopy: buffer.data, count: buffer.rowBytes * image.height, deallocator: .free)
    }

    func edges(near side: CGRectEdge, position: CGFloat, in rect: CGRect) -> [SelectionSnapEdge] {
        let vertical = side.isX
        let low = vertical ? rect.minY : rect.minX
        let high = vertical ? rect.maxY : rect.maxX
        let length = vertical ? rect.height : rect.width
        let tangentLimit = vertical ? screenSize.height : screenSize.width
        let normalLimit = vertical ? screenSize.width : screenSize.height
        guard length >= 24, low >= 0, high <= tangentLimit.nextUp,
              position >= 0, position <= normalLimit.nextUp else { return [] }

        let radius: CGFloat = 6
        let limit = vertical ? width : height
        let normalScale = vertical ? scale.width : scale.height
        let center = (vertical ? position : screenSize.height - position) * normalScale
        // Look three pixels beyond the search radius to resolve strokes before clipping.
        let first = Int(max(1, (center - radius * normalScale).rounded(.up) - 3))
        let last = Int(min(CGFloat(limit - 1), (center + radius * normalScale).rounded(.down) + 3))
        guard first <= last else { return [] }

        let step = vertical ? 4 : rowBytes
        let start = vertical ? screenSize.height - high : low
        let samples = tangentOffsets(vertical: vertical, start: start, length: length)
        let outerIsLater = side == .maxXEdge || side == .minYEdge
        return bytes.withUnsafeBytes { (data: UnsafeRawBufferPointer) in
            var edges = [SelectionSnapEdge]()
            var k = first
            while k <= last {
                var peak = k, strongest = 0
                while k <= last {
                    let score = Self.strength(at: k * step, step: step, samples: samples, in: data)
                    guard score > 0 else { break }
                    if score > strongest || (score == strongest && outerIsLater) {
                        peak = k
                        strongest = score
                    }
                    k += 1
                }
                k += 1
                guard strongest > 0 else { continue }
                let point = vertical ? CGFloat(peak) / normalScale : screenSize.height - CGFloat(peak) / normalScale
                guard abs(point - position) <= radius + 1e-9 else { continue }
                guard edges.count < 2 else { return [] }
                edges.append(SelectionSnapEdge(source: .content, side: side, position: point, span: low...high))
            }
            return edges
        }
    }

    private typealias Sample = (center: Int, before: Int, after: Int)

    private func tangentOffsets(vertical: Bool, start: CGFloat, length: CGFloat) -> [Sample] {
        let across = vertical ? rowBytes : 4
        let tangentScale = vertical ? scale.height : scale.width
        let lastPixel = CGFloat((vertical ? height : width) - 1)
        func offset(_ point: CGFloat) -> Int {
            Int(min(lastPixel, point * tangentScale)) * across
        }

        let count = 11
        let inset = min(8, length / 5)
        let spacing = (length - 2 * inset) / CGFloat(count)
        return (0..<count).map { index in
            let along = start + inset + (CGFloat(index) + 0.5) * spacing
            return (offset(along), offset(along - 2), offset(along + 2))
        }
    }

    private static func strength(
        at boundary: Int, step: Int, samples: [Sample], in data: UnsafeRawBufferPointer
    ) -> Int {
        // Boundary k separates pixels k-1 and k. Verify the dominant RGB channel at both neighbors.
        func difference(_ offset: Int) -> Int {
            Int(data[boundary + offset]) - Int(data[boundary + offset - step])
        }

        let threshold = 8
        var rising = 0, falling = 0, total = 0
        for (center, before, after) in samples {
            var channel = 0, contrast = 0
            for c in 0..<3 {
                let delta = difference(center + c)
                if abs(delta) > abs(contrast) {
                    contrast = delta
                    channel = c
                }
            }
            guard abs(contrast) >= threshold else { continue }
            let sign = contrast.signum()
            guard difference(before + channel) * sign >= threshold,
                  difference(after + channel) * sign >= threshold else { continue }
            if sign > 0 { rising += 1 } else { falling += 1 }
            total += abs(contrast)
        }
        return max(rising, falling) >= 7 ? total : 0
    }
}
