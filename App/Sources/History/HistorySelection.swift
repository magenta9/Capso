import Foundation

/// The carousel follows an ID through inserts and edits, and a position through deletions.
/// PDF collections can receive focus but never participate in capture operations.
struct HistorySelection {
    private(set) var ids: [UUID] = []
    private(set) var index = 0
    private(set) var selected: Set<UUID> = []
    private var captureCount = 0
    private var anchor: Int?

    var currentID: UUID? { ids.indices.contains(index) ? ids[index] : nil }

    mutating func reload(captures: [UUID], collections: [UUID]) {
        let previous = currentID
        let wasCapture = index < captureCount
        let anchorID = anchor.map { ids[$0] }
        ids = captures + collections
        captureCount = captures.count
        anchor = anchorID.flatMap { captures.firstIndex(of: $0) }
        if selected.count > 1 { selected.formIntersection(captures) }
        if let previous, let newIndex = ids.firstIndex(of: previous) {
            index = newIndex
            if selected.count == 1 { anchor = index }
        } else if let survivor = captures.firstIndex(where: selected.contains) {
            index = survivor
            anchor = survivor
        } else {
            let count = wasCapture && !captures.isEmpty ? captures.count : ids.count
            select(at: min(index, max(0, count - 1)))
        }
    }

    mutating func focus(_ id: UUID) {
        if let position = ids.firstIndex(of: id) { select(at: position) }
    }

    mutating func move(by distance: Int, extending: Bool = false) {
        select(at: min(max(0, index + distance), max(0, ids.count - 1)), extending: extending)
    }

    mutating func select(at position: Int, extending: Bool = false, toggling: Bool = false) {
        guard ids.indices.contains(position) else {
            if ids.isEmpty { index = 0; anchor = nil; selected.removeAll() }
            return
        }
        index = position
        guard position < captureCount else {
            selected.removeAll()
            anchor = nil
            return
        }
        if extending, let anchor {
            selected = Set(ids[min(position, anchor)...max(position, anchor)])
        } else if toggling {
            // A focused capture is always a target of Return, Space and Delete.
            if selected.count > 1, selected.remove(ids[position]) != nil {
                index = ids.firstIndex(where: selected.contains) ?? position
            } else {
                selected.insert(ids[position])
            }
            anchor = index
        } else {
            anchor = position
            selected = [ids[position]]
        }
    }
}

struct HistoryStripLayout {
    static let height: CGFloat = 166
    let width: CGFloat
    var cardWidth: CGFloat { min(256, max(0, width - 92)) }
    var stride: CGFloat { cardWidth + 22 }

    func visibleIndices(center: Int, count: Int) -> Range<Int> {
        let radius = Int(ceil(width / (2 * stride))) + 1
        return max(0, center - radius)..<min(center + radius + 1, count)
    }
}
