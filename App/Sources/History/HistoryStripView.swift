import HistoryKit
import SharedKit
import SwiftUI

struct HistoryStripView: View {
    let coordinator: HistoryCoordinator
    let onInteract: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var translation: CGFloat = 0

    private var selection: HistorySelection { coordinator.selection }

    var body: some View {
        GeometryReader { geometry in
            let layout = HistoryStripLayout(width: geometry.size.width)
            let range = layout.visibleIndices(center: selection.index, count: selection.ids.count)
            let visible = range.map { (index: $0, id: selection.ids[$0]) }
            ZStack {
                ForEach(visible, id: \.id) { item in
                    let current = item.index == selection.index
                    let selected = selection.selected.contains(item.id)
                    card(at: item.index, selected: selected)
                        .frame(width: layout.cardWidth, height: min(geometry.size.height, HistoryStripLayout.height))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay {
                            RoundedRectangle(cornerRadius: 10)
                                .strokeBorder(current || selected ? Color.accentColor : .white.opacity(0.14),
                                              lineWidth: current ? 3 : selected ? 2 : 1)
                                .allowsHitTesting(false)
                        }
                        .overlay(alignment: .bottomLeading) {
                            if selected && selection.selected.count > 1 {
                                Image(systemName: "checkmark.circle.fill")
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, Color.accentColor)
                                    .padding(8)
                                    .allowsHitTesting(false)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { open(item.id) }
                        .onTapGesture { select(item.id) }
                        .accessibilityAddTraits(current || selected ? .isSelected : [])
                        .offset(x: CGFloat(item.index - selection.index) * layout.stride + translation)
                        // Animate position without retaining offscreen thumbnails for a fade.
                        .transition(.identity)
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: selection.index)
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .mask {
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .white, location: 0.08),
                                       .init(color: .white, location: 0.92), .init(color: .clear, location: 1)],
                               startPoint: .leading, endPoint: .trailing)
            }
            .contentShape(Rectangle())
            .simultaneousGesture(pan(layout))
            .overlay {
                HStack {
                    arrow(-1, symbol: "chevron.left", label: "Previous")
                    Spacer()
                    arrow(1, symbol: "chevron.right", label: "Next")
                }
                .padding(.horizontal, 12)
            }
        }
    }

    @ViewBuilder private func card(at index: Int, selected: Bool) -> some View {
        if coordinator.entries.indices.contains(index) {
            let entry = coordinator.entries[index]
            HistoryItemView(
                entry: entry, coordinator: coordinator,
                entriesForCollectionAction: selected && selection.selected.count > 1
                    ? coordinator.visibleSelection(selection.selected).filter { !$0.isRecording } : nil
            )
            .accessibilityElement(children: .contain)
            .accessibilityLabel(entry.historyTitle)
            .accessibilityAction { select(entry.id) }
        } else {
            let position = index - coordinator.entries.count
            if coordinator.collections.indices.contains(position) {
                let collection = coordinator.collections[position]
                HistoryCollectionCard(summary: collection, coordinator: coordinator)
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(collection.collection.title)
                    .accessibilityAction { select(collection.id) }
            }
        }
    }

    private func select(_ id: UUID) {
        guard let index = selection.ids.firstIndex(of: id) else { return }
        onInteract()
        coordinator.selection.select(at: index, extending: NSEvent.modifierFlags.contains(.shift),
                                     toggling: NSEvent.modifierFlags.contains(.command))
    }

    private func open(_ id: UUID) {
        coordinator.selection.focus(id)
        guard selection.currentID == id else { return }
        if let entry = coordinator.currentEntry { coordinator.editEntry(entry) }
        else { coordinator.openCollection(id) }
    }

    private func pan(_ layout: HistoryStripLayout) -> some Gesture {
        DragGesture(minimumDistance: 10)
            .updating($translation) { drag, offset, _ in
                offset = min(layout.stride, max(-layout.stride, drag.translation.width))
            }
            .onEnded { drag in
                let delta = drag.predictedEndTranslation.width
                guard abs(delta) > 32 else { return }
                onInteract()
                let distance = max(1, Int((abs(delta) / layout.stride).rounded()))
                coordinator.selection.move(by: delta < 0 ? distance : -distance)
            }
    }

    private func arrow(_ step: Int, symbol: String, label: LocalizedStringKey) -> some View {
        let enabled = selection.ids.indices.contains(selection.index + step)
        return Button {
            onInteract()
            coordinator.selection.move(by: step)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.black.opacity(0.69), in: Circle())
                .overlay { Circle().strokeBorder(.white.opacity(0.18)) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }
}

extension HistoryEntry {
    var historyTitle: String {
        for value in [sourceWindowTitle, sourceAppName] {
            if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return value }
        }
        if longCaptureSource == .subtitles { return String(localized: "Subtitle Capture") }
        if longCaptureSource == .scrolling { return String(localized: "Scrolling Capture") }
        switch captureMode {
        case .area: return String(localized: "Area Capture")
        case .fullscreen: return String(localized: "Fullscreen")
        case .window: return String(localized: "Window")
        case .recording: return String(localized: "Recording")
        case .gif: return String(localized: "GIF")
        case .pdfPage: return String(localized: "PDF Page")
        }
    }
}
