import SwiftUI
import UniformTypeIdentifiers
import HistoryKit
import SharedKit

struct HistoryView: View {
    @Bindable var coordinator: HistoryCoordinator
    var onQuickLook: ([URL]) -> Void = { _ in }

    @State private var isDropTargeted = false
    @State private var reopening: Task<Void, Never>?
    @FocusState private var focused: Focus?
    private enum Focus { case strip, search }

    private var selection: HistorySelection { coordinator.selection }
    private var selectedEntries: [HistoryEntry] {
        if let current = coordinator.currentEntry, selection.selected == [current.id] { return [current] }
        return coordinator.visibleSelection(selection.selected)
    }

    var body: some View {
        Group {
            if let collection = coordinator.activeCollection {
                VStack(spacing: 0) {
                    statusBanner
                    HistoryCollectionDetailView(collection: collection, coordinator: coordinator, onQuickLook: onQuickLook)
                }
                .onExitCommand { coordinator.closeCollection() }
            } else {
                browser
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.098, green: 0.106, blue: 0.133))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isDropTargeted ? Color.accentColor : .white.opacity(0.14), lineWidth: isDropTargeted ? 3 : 1)
                .allowsHitTesting(false)
        }
        .preferredColorScheme(.dark)
        .onChange(of: coordinator.settings.aiAgentsEnabled) { coordinator.refreshAgentAccess() }
        .onDisappear { reopening?.cancel() }
    }

    private var browser: some View {
        VStack(spacing: 0) {
            header
                .frame(height: 28)
                .padding(.horizontal, 16)
                .padding(.top, 15)

            statusBanner

            if coordinator.isSavingFocusedCapture {
                ProgressView("Saving capture to history…")
                    .frame(maxHeight: .infinity)
            } else if coordinator.pendingFocus != nil {
                VStack(spacing: 10) {
                    Text("This capture is unavailable in history.")
                    Button("All") { coordinator.setFilter(.all) }
                }
                .frame(maxHeight: .infinity)
            } else if selection.currentID != nil {
                HistoryStripView(coordinator: coordinator) {
                    coordinator.showSearch = false
                    focused = .strip
                }
                .padding(.vertical, 10)
                footer
            } else if coordinator.showsNoMatches {
                HistoryNoMatchesView(coordinator: coordinator)
            } else {
                emptyState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusable()
        .focused($focused, equals: .strip)
        .focusEffectDisabled()
        .onAppear { focused = .strip }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .return, .delete, .deleteForward, KeyEquivalent("\u{7F}")]) { press in
            guard focused == .strip, !coordinator.showFilters, coordinator.pendingFocus == nil else { return .ignored }
            switch press.key {
            case .leftArrow, .rightArrow:
                coordinator.selection.move(by: press.key == .leftArrow ? -1 : 1, extending: press.modifiers.contains(.shift))
            case .return: openCurrent()
            default: coordinator.confirmDelete(selectedEntries)
            }
            return .handled
        }
        .historyQuickLook {
            guard focused != .search, !coordinator.showFilters, coordinator.pendingFocus == nil else { return }
            let urls = selectedEntries.compactMap { coordinator.fullImageURL(for: $0) }
            if urls.isEmpty && !selectedEntries.isEmpty {
                coordinator.notice = String(localized: "The original file is missing or unreadable.")
            } else if !urls.isEmpty {
                onQuickLook(urls)
            }
        }
        .onExitCommand {
            if coordinator.showFilters { coordinator.showFilters = false }
            else if coordinator.showSearch { escapeSearch() }
            else { coordinator.browserWindow?.close() }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted, perform: handlePDFDrop)
        .onChange(of: coordinator.currentFilter) {
            coordinator.showSearch = false
            focused = .strip
        }
        .onChange(of: coordinator.showFilters) { if !coordinator.showFilters { focused = .strip } }
        .onChange(of: coordinator.showSearch) {
            guard !coordinator.showSearch else { return }
            // AppKit finishes resigning its field editor on the next run-loop turn.
            Task { @MainActor in
                await Task.yield()
                if !coordinator.showSearch { focused = .strip }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if coordinator.showSearch {
                searchBox
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        ForEach(HistoryFilter.primary, id: \.self) { filter in
                            categoryButton(filter)
                        }
                        categoryMenu(compact: false)
                    }
                    .fixedSize()
                    .padding(.leading, 126)
                    .frame(maxWidth: .infinity)
                    categoryMenu(compact: true)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 6) {
                Button(action: beginSearch) { toolIcon("magnifyingglass", active: coordinator.showSearch) }
                    .keyboardShortcut("f", modifiers: .command)
                    .accessibilityLabel("Search apps and titles")
                    .help("Search apps and titles")
                    .disabled(!coordinator.filtersEnabled)
                Button { coordinator.showFilters.toggle() } label: {
                    toolIcon("line.3.horizontal.decrease", active: coordinator.showsFilterChips)
                }
                .accessibilityLabel("Filters")
                .help("Filters")
                .disabled(!coordinator.filtersEnabled)
                .popover(isPresented: $coordinator.showFilters, arrowEdge: .bottom) {
                    HistoryFiltersView(coordinator: coordinator)
                        .frame(height: min(470, 320 + CGFloat(coordinator.sourceOptions.count + coordinator.statusOptions.count - 1) * 28))
                }

                Menu { moreActions } label: { toolIcon("ellipsis") }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 26)
                    .accessibilityLabel("More")
                    .help("More")

                Button { coordinator.browserWindow?.close() } label: { toolIcon("xmark") }
                    .accessibilityLabel("Close")
                    .help("Close")
                    .keyboardShortcut("w", modifiers: .command)
            }
            .buttonStyle(.plain)
        }
    }

    private func toolIcon(_ name: String, active: Bool = false) -> some View {
        Image(systemName: name)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white.opacity(active ? 1 : 0.85))
            .frame(width: 26, height: 26)
            .background(active ? Color.accentColor.opacity(0.6) : .white.opacity(0.105), in: Circle())
            .contentShape(Circle())
    }

    private func categoryButton(_ filter: HistoryFilter) -> some View {
        let selected = coordinator.currentFilter == filter
        return Button { coordinator.setFilter(filter) } label: {
            Text(verbatim: filter.title)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 13)
                .frame(height: 26)
                .background(selected ? Color.accentColor.opacity(0.42) : .white.opacity(0.085), in: Capsule())
                .overlay { Capsule().strokeBorder(selected ? Color.accentColor : .white.opacity(0.1)) }
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func categoryMenu(compact: Bool) -> some View {
        let filter = coordinator.currentFilter
        let isExtra = !HistoryFilter.primary.contains(filter)
        return Menu {
            Picker("Capture Type", selection: Binding(get: { coordinator.currentFilter }, set: { coordinator.setFilter($0) })) {
                ForEach(HistoryFilter.primary + [.screenshots, .fullscreen, .recordings, .collections], id: \.self) { option in
                    let count = coordinator.entryCount(for: option)
                    let collections = option == .all && !coordinator.filterState.isActive ? coordinator.collections.count : 0
                    Text(verbatim: "\(option.title) (\(count + collections))").tag(option)
                }
            }
            .pickerStyle(.inline)
        } label: {
            HStack(spacing: 4) {
                if compact || isExtra { Text(verbatim: filter.title).lineLimit(1) }
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
            }
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(compact || isExtra ? Color.accentColor.opacity(0.45) : .white.opacity(0.09), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: !compact, vertical: true)
        .accessibilityLabel("Capture Type")
    }

    private var searchBox: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search apps and titles", text: Binding(
                get: { coordinator.searchText }, set: { coordinator.updateSearch($0) }
            ))
            .textFieldStyle(.plain)
            .focused($focused, equals: .search)
            .onAppear { focused = .search }
            .onSubmit { endSearch() }
            .onExitCommand { escapeSearch() }
            if !coordinator.searchText.isEmpty {
                Button { coordinator.updateSearch("") } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear Search")
            }
            Button("Done") { endSearch() }.buttonStyle(.borderless)
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
    }

    private func beginSearch() {
        coordinator.showSearch = true
        focused = .search
    }

    private func endSearch() {
        coordinator.showSearch = false
    }

    private func escapeSearch() {
        if coordinator.escapeSearch() { endSearch() }
    }

    private var footer: some View {
        VStack(spacing: 8) {
            HStack(spacing: 9) {
                if let entry = coordinator.currentEntry {
                    Text(verbatim: entry.historyTitle).fontWeight(.semibold).truncationMode(.middle)
                    if let agent = entry.agentName {
                        Label(agent, systemImage: "person.badge.key").foregroundStyle(.secondary)
                            .accessibilityLabel(String(localized: "Captured by \(agent)"))
                    }
                    if entry.cloudURL != nil {
                        let stale = coordinator.hasOlderLink(entry)
                        Image(systemName: stale ? "exclamationmark.icloud" : "checkmark.icloud.fill")
                            .foregroundStyle(stale ? Color.orange : .blue)
                            .help(stale ? String(localized: "This link contains an earlier version.") : String(localized: "Uploaded to cloud"))
                    }
                    if entry.isRecording {
                        Text("Original preview").foregroundStyle(.secondary)
                    }
                    Text(CaptureRelativeTime.string(for: entry.createdAt))
                        .foregroundStyle(.secondary)
                        .help(entry.createdAt.formatted() + " · \(entry.imageWidth) × \(entry.imageHeight)")
                } else if let collection = coordinator.currentCollection {
                    Text(verbatim: collection.collection.title).fontWeight(.semibold)
                    Text("\(collection.pageCount) pages").foregroundStyle(.secondary)
                }
                Text(verbatim: "\(selection.index + 1) / \(selection.ids.count)")
                    .foregroundStyle(.secondary).monospacedDigit().layoutPriority(1)
            }
            .font(.system(size: 13))
            .lineLimit(1)
            .padding(.horizontal, 18)

            if selection.selected.count > 1 {
                Menu { selectionActions } label: {
                    Label("\(selection.selected.count) selected", systemImage: "checkmark.circle")
                }
                .fixedSize()
                .controlSize(.large)
                .frame(height: 32)
            } else {
                Button(action: openCurrent) {
                    Label(primaryAction, systemImage: primaryIcon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .frame(height: 32)
                        .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(reopening != nil)
            }
        }
        .padding(.bottom, 16)
    }

    private var primaryAction: LocalizedStringKey {
        if coordinator.currentCollection != nil { return "Open PDF Collection" }
        return coordinator.currentEntry?.isRecording == true ? "Edit Recording" : "Reopen in Quick Access"
    }

    private var primaryIcon: String {
        if coordinator.currentCollection != nil { return "folder" }
        return coordinator.currentEntry?.isRecording == true ? "film" : "arrow.uturn.backward"
    }

    private func openCurrent() {
        guard selection.selected.count < 2, reopening == nil else { return }
        if let collection = coordinator.currentCollection {
            coordinator.openCollection(collection.id)
        } else if let entry = coordinator.currentEntry {
            if entry.isRecording {
                coordinator.editEntry(entry)
            } else {
                reopening = Task {
                    defer { reopening = nil }
                    await coordinator.reopenScreenshot(entry)
                }
            }
        }
    }

    @ViewBuilder private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "photo.on.rectangle").font(.system(size: 28)).foregroundStyle(.secondary)
            if coordinator.loadFailed {
                Text("Could not read the history library.")
            } else if coordinator.currentFilter == .collections {
                Button("Import PDF") { coordinator.importPDFWithPanel() }
            } else if coordinator.currentFilter != .all {
                Text("No matching captures")
                Button("All") { coordinator.setFilter(.all) }
            } else if !coordinator.settings.historyEnabled {
                Text("History is off. Turn it on in Settings → General → History.")
            } else {
                Text("No captures yet")
            }
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24)
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder private var moreActions: some View {
        Button("Import PDF") { coordinator.importPDFWithPanel() }
        if coordinator.pendingFocus == nil {
            if let current = coordinator.currentEntry, !current.isRecording {
                let day = dayLabel(for: current.createdAt)
                Button("Export Screenshots as PDF · \(day)") {
                    let entries = coordinator.entries.filter { coordinator.calendar.isDate($0.createdAt, inSameDayAs: current.createdAt) }
                    coordinator.exportAsPDF(entries)
                }
            }
            if !selection.selected.isEmpty {
                Divider()
                selectionActions
            }
        }
        Divider()
        let count = coordinator.libraryCount
        let size = ByteCountFormatter.string(fromByteCount: coordinator.totalSize, countStyle: .file)
        Text("\(count) items · \(size)")
        let retention = HistoryRetention(rawValue: coordinator.settings.historyRetention) ?? .oneMonth
        switch retention {
        case .oneWeek: Text("Keeping 1 week")
        case .twoWeeks: Text("Keeping 2 weeks")
        case .oneMonth: Text("Keeping 1 month")
        case .unlimited: Text("Keeping indefinitely")
        }
        Button("Clear History", role: .destructive, action: confirmClearHistory)
            .disabled(count == 0 || coordinator.loadFailed || coordinator.pendingFocus != nil)
    }

    @ViewBuilder private var selectionActions: some View {
        let selected = selectedEntries
        let screenshots = selected.filter { !$0.isRecording }
        if !screenshots.isEmpty {
            Button("Export PDF (\(screenshots.count))") { coordinator.exportAsPDF(screenshots) }
            if !coordinator.collections.isEmpty {
                Menu("Add to PDF Collection") {
                    ForEach(coordinator.collections) { summary in
                        Button(summary.collection.title) { coordinator.addEntries(screenshots, toCollection: summary.id) }
                    }
                }
            }
        }
        Button("Delete Selected (\(selected.count))", role: .destructive) { coordinator.confirmDelete(selected) }
    }

    func dayLabel(for date: Date) -> String {
        let calendar = coordinator.calendar
        let today = calendar.startOfDay(for: coordinator.referenceDate)
        if calendar.isDate(date, inSameDayAs: today) { return String(localized: "Today") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
           calendar.isDate(date, inSameDayAs: yesterday) { return String(localized: "Yesterday") }
        let formatter = DateFormatter()
        formatter.locale = calendar.locale ?? .current
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.setLocalizedDateFormatFromTemplate("yMMMd")
        return formatter.string(from: date)
    }

    @ViewBuilder private var statusBanner: some View {
        if let progress = coordinator.pdfImportProgress {
            pdfImportProgressBanner(progress)
        } else if let message = coordinator.pdfImportError ?? coordinator.notice {
            pdfImportErrorBanner(message)
        } else if coordinator.loadFailed {
            HStack {
                Label("History is unavailable.", systemImage: "exclamationmark.triangle")
                Button("Retry") { coordinator.loadEntries() }
            }
            .font(.callout)
            .padding(.top, 6)
        } else if coordinator.activeCollectionID == nil && coordinator.showsFilterChips && !coordinator.showsNoMatches {
            HistoryFilterChips(coordinator: coordinator)
        }
    }

    private func pdfImportProgressBanner(_ progress: HistoryCoordinator.PDFImportProgress) -> some View {
        HStack(spacing: 10) {
            ProgressView(value: progress.fraction)
                .frame(width: 120)
            Text("Importing \(progress.fileName) (\(progress.completedPages)/\(progress.totalPages))…")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Button("Cancel") {
                coordinator.cancelPDFImport()
            }
            .buttonStyle(.borderless)
            .font(.system(size: 11.5, weight: .medium))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.25))
    }

    private func pdfImportErrorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 12))
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .help(message)
            Spacer()
            Button {
                if coordinator.pdfImportError != nil { coordinator.dismissPDFImportError() } else { coordinator.notice = nil }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10))
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .background(Color.orange.opacity(0.1))
    }

    private func handlePDFDrop(providers: [NSItemProvider]) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !matching.isEmpty else { return false }

        Task { @MainActor in
            var urls: [URL] = []
            for provider in matching {
                if let url = await Self.loadFileURL(from: provider) {
                    urls.append(url)
                }
            }
            let pdfs = urls.filter { $0.pathExtension.lowercased() == "pdf" }
            if !pdfs.isEmpty {
                coordinator.importPDFFiles(pdfs)
            }
        }
        return true
    }

    static func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let url = item as? URL {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }


    // MARK: - Destructive actions

    static func clearHistoryAlert(_ summary: HistoryCoordinator.ClearSummary) -> NSAlert {
        var message = String(localized: "Screenshots: \(summary.screenshots) · Recordings: \(summary.recordings) · PDF collections: \(summary.collections)")
        if summary.filtered {
            message += "\n" + String(localized: "This includes items not currently shown.")
        }
        return HistoryDeletion.alert(
            title: String(localized: "Delete all history from this Mac?"),
            message: message,
            action: String(localized: "Clear History")
        )
    }

    private func confirmClearHistory() {
        guard let window = coordinator.browserWindow else { return }
        let summary = coordinator.clearSummary
        Self.clearHistoryAlert(summary).beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else { return }
            // A capture or import may have finished while the sheet was open.
            coordinator.loadEntries()
            guard !coordinator.loadFailed else { return }
            guard coordinator.clearSummary == summary else {
                confirmClearHistory()
                return
            }
            coordinator.clearAll()
        }
    }
}

private extension HistoryFilter {
    static var primary: [HistoryFilter] { [.all, .area, .window, .longCapture] }
    var title: String {
        switch self {
        case .all: String(localized: "All")
        case .screenshots: String(localized: "Screenshots")
        case .area: String(localized: "Area")
        case .window: String(localized: "Window")
        case .longCapture: String(localized: "Long Capture")
        case .fullscreen: String(localized: "Fullscreen")
        case .recordings: String(localized: "Recordings")
        case .collections: String(localized: "PDF Collections")
        }
    }
}
