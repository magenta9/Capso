import HistoryKit
import SwiftUI

struct HistoryCollectionCard: View {
    let summary: HistoryCollectionSummary
    let coordinator: HistoryCoordinator

    @State private var isHovered = false
    @State private var coverImage: NSImage?
    @State private var showRenameSheet = false

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6)
                        .fill(.white.opacity(0.05))
                        .offset(x: 3, y: -3)
                        .scaleEffect(0.96)

                    coverView
                        .frame(maxWidth: .infinity)
                        .aspectRatio(16.0 / 10.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                // PDF Deck badge
                HStack(spacing: 3) {
                    Image(systemName: "doc.richtext")
                        .font(.system(size: 8.5, weight: .semibold))
                    Text("\(summary.pageCount)")
                        .font(.system(size: 9, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.purple.opacity(0.88))
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .padding(6)

                if isHovered {
                    HStack(spacing: 5) {
                        cardActionButton("folder", help: String(localized: "Open PDF Collection")) {
                            coordinator.openCollection(summary.id)
                        }
                        cardActionButton("square.and.arrow.up", help: String(localized: "Export PDF")) {
                            coordinator.exportCollectionAsPDF(summary.collection)
                        }
                        cardActionButton("trash", help: String(localized: "Delete Collection")) {
                            coordinator.confirmDeleteCollection(summary)
                        }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(.white.opacity(isHovered ? 0.14 : 0.06), lineWidth: 0.5)
            )

        }
        .background(.white.opacity(isHovered ? 0.07 : 0.035))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(.white.opacity(isHovered ? 0.14 : 0.06), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(isHovered ? 0.22 : 0), radius: 8, y: 2)
        .onHover { isHovered = $0 }
        .task(id: summary.coverEntry.map { HistoryThumbnail($0, coordinator: coordinator) }) {
            coverImage = nil
            guard let cover = summary.coverEntry else { return }
            let image = await HistoryThumbnail.load(cover, coordinator: coordinator)
            if !Task.isCancelled { coverImage = image }
        }
        .contextMenu {
            Button("Open") { coordinator.openCollection(summary.id) }
            Button("Export PDF…") { coordinator.exportCollectionAsPDF(summary.collection) }
            Button("Rename…") { showRenameSheet = true }
            Divider()
            Button("Delete Collection", role: .destructive) {
                coordinator.confirmDeleteCollection(summary)
            }
        }
        .sheet(isPresented: $showRenameSheet) {
            HistoryCollectionRenameSheet(collection: summary.collection, coordinator: coordinator)
        }
    }

    @ViewBuilder
    private var coverView: some View {
        if let coverImage {
            Image(nsImage: coverImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
        } else {
            Rectangle()
                .fill(.quaternary.opacity(0.3))
                .overlay {
                    Image(systemName: "doc.richtext")
                        .font(.system(size: 22))
                        .foregroundStyle(.quaternary)
                }
        }
    }

    private func cardActionButton(_ systemImage: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .frame(width: 30, height: 30)
                .background(.black.opacity(0.58))
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(.white.opacity(0.14), lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .cardActionKeys(action)
        .help(help)
    }
}

struct HistoryCollectionRenameSheet: View {
    let collection: HistoryCollection
    let coordinator: HistoryCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var title: String

    init(collection: HistoryCollection, coordinator: HistoryCoordinator) {
        self.collection = collection
        self.coordinator = coordinator
        _title = State(initialValue: collection.title)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename PDF Collection")
                .font(.system(size: 14, weight: .semibold))
            TextField("Collection Title", text: $title)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    coordinator.renameCollection(collection.id, to: title)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 300)
    }
}
