import CoreGraphics
import Foundation

/// Strict rescans work in image pixels. Only fully painted pixels count as solid coverage.
enum RedactionCoverage {
    // Bound fragmentation of a finding. A source layer may still need one backing
    // at its own depth so we never repaint existing solid colors above it.
    private static let fragmentLimit = 64

    struct Layer {
        let rect: CGRect
        let filterIndex: Int?
        let partial: CGRect

        init?(_ mask: PixelateObject, index: Int, bounds: CGRect) {
            if mask.mode != .solid {
                filterIndex = index
                rect = PixelateObject.normalizedCropRect(mask.rect, imageBounds: bounds)
                partial = .null
                return
            }
            let clipped = mask.rect.intersection(bounds)
            guard mask.style.opacity >= 1, !clipped.isEmpty else { return nil }
            filterIndex = nil
            let x = ceil(clipped.minX), y = ceil(clipped.minY)
            rect = CGRect(x: x, y: y, width: max(0, floor(clipped.maxX) - x), height: max(0, floor(clipped.maxY) - y))
            partial = clipped == clipped.integral ? .null : clipped.integral
        }
    }

    struct Pieces {
        var filters: [CGRect] = []
        var solids: [CGRect] = []
        var backings: [(rect: CGRect, index: Int)] = []
        var isEmpty: Bool { filters.isEmpty && solids.isEmpty && backings.isEmpty }
    }

    static func pieces(in target: CGRect, layers: [Layer], solid: Bool) -> Pieces {
        var covered: [CGRect] = []
        var edges: [CGRect] = []
        var result = Pieces()
        for layer in layers {
            if !solid, layer.partial.intersects(target) { edges.append(layer.partial) }
            let overlap = layer.rect.intersection(target)
            guard !overlap.isEmpty else { continue }
            // For a solid pass every visible filter must be covered. A filter pass only
            // needs to repair 1×1 samples, which draw the original pixel unchanged.
            if let index = layer.filterIndex, solid || (layer.rect.width == 1 && layer.rect.height == 1) {
                let available = fragmentLimit - result.solids.count
                let exposed = gaps(in: overlap, outside: covered, stoppingAt: available + 1)
                if exposed.count <= available {
                    result.solids += exposed
                } else {
                    result.backings.append((overlap, index + 1))
                }
            }
            if overlap == target { return result }
            covered.append(overlap)
        }

        let available = fragmentLimit - result.solids.count
        var pending = gaps(in: target, outside: covered, stoppingAt: available + 1)
        if pending.count > available {
            result.backings.append((target, 0))
            return result
        }
        if solid {
            result.solids += pending
            return result
        }

        // Partially painted pixels must not be overwritten by a source-sampling filter.
        var seals: [CGRect] = []
        for edge in edges where !pending.isEmpty {
            var next: [CGRect] = []
            for piece in pending {
                let cut = piece.intersection(edge)
                guard !cut.isEmpty else {
                    next.append(piece)
                    continue
                }
                seals.append(cut)
                next += gaps(in: piece, outside: [cut], stoppingAt: 4)
            }
            pending = next
            if pending.count + seals.count > available {
                result.backings.append((target, 0))
                return result
            }
        }
        result.solids += seals
        for piece in pending {
            if piece.width < 2 || piece.height < 2 {
                result.solids.append(piece)
            } else {
                result.filters.append(piece)
            }
        }
        return result
    }

    /// Within each horizontal band the same rectangles are active. Merge their x-intervals
    /// once, stopping when the number of editable pieces would exceed our limit.
    private static func gaps(in target: CGRect, outside rects: [CGRect], stoppingAt limit: Int) -> [CGRect] {
        guard !rects.isEmpty else { return [target] }
        var cuts = [target.minY, target.maxY]
        var obstacles: [CGRect] = []
        for rect in rects {
            let overlap = rect.intersection(target)
            guard !overlap.isEmpty else { continue }
            if overlap == target { return [] }
            if overlap.minY > target.minY { cuts.append(overlap.minY) }
            if overlap.maxY < target.maxY { cuts.append(overlap.maxY) }
            obstacles.append(overlap)
        }
        cuts.sort()
        if cuts.count > 2 { obstacles.sort { $0.minY < $1.minY } }
        var active: [CGRect] = []
        var next = 0
        var result: [CGRect] = []
        for (top, bottom) in zip(cuts, cuts.dropFirst()) where bottom > top {
            // Retire finished rows instead of rescanning the entire stack for every band.
            active.removeAll { $0.maxY <= top }
            let start = next
            while next < obstacles.count, obstacles[next].minY <= top {
                active.append(obstacles[next])
                next += 1
            }
            if next != start { active.sort { $0.minX < $1.minX } }
            var x = target.minX
            func append(until end: CGFloat) {
                if top != target.minY, let i = result.lastIndex(where: {
                    $0.minX == x && $0.maxX == end && $0.maxY == top
                }) {
                    result[i].size.height += bottom - top
                } else {
                    result.append(CGRect(x: x, y: top, width: end - x, height: bottom - top))
                }
            }
            for rect in active {
                if rect.minX > x {
                    append(until: rect.minX)
                    if result.count == limit { return result }
                }
                x = max(x, rect.maxX)
                if x >= target.maxX { break }
            }
            if x < target.maxX {
                append(until: target.maxX)
                if result.count == limit { return result }
            }
        }
        return result
    }
}
